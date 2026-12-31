# Kyorux changelog

Kyorux changes relative to Kong Gateway 3.9.4. Kong's changelog is in
[CHANGELOG.md](CHANGELOG.md).

## Unreleased

## 1.0.5 - 2026-12-31

- **Security:** update PCRE2 from 10.49 to 10.50, which fixes twelve advisories.
  Two are high severity: out-of-bounds writes in JIT matching
  (GHSA-46fg-xrp3-pq67 and GHSA-xp6h-2mfg-88g9). They need a crafted regular
  expression, not a crafted request, so they matter when people you do not
  fully trust can write routes or plugin settings, for example Ingress and
  KongPlugin resources in a shared cluster.
- **Security:** `jwt` now checks every configured cookie, header and query
  argument, including those past the default limit of 100. Conflicting
  tokens trigger 401 `Multiple tokens provided`. Previously, an upstream
  could use a different token from the one the gateway verified.
  [Kong/kong#15133](https://github.com/Kong/kong/issues/15133)
- Routes that match by host now work when the `Host` header comes after more
  than 100 other headers (`lua_max_req_headers`). The router did not see it and
  answered 404. The same applies to the forwarded headers that the proxy reads.
- A target added to an upstream with health checks is no longer reported
  `UNHEALTHY`, and left out of the balancer, without any failure. With several
  workers, editing an upstream's health checks and then adding targets could
  leave a target stuck unhealthy on every worker until it was removed (issue
  #317). Failures reported by passive or active checks still mark targets
  unhealthy, also across balancer rebuilds.
- The [Helm chart](charts/kyorux/README.md#standalone-gateway) can now run
  a standalone gateway with namespace permissions alone. Use a DB-less
  ConfigMap or external PostgreSQL and an Admin token Secret. Existing
  installs keep Kong Ingress Controller by default.

## 1.0.4 - 2026-12-28

- **Security:** backport fixes to bundled OpenSSL 3.5.10 for excessive CPU use
  during certificate verification (CVE-2026-120664), URI name constraints,
  TLS 1.3 session resumption and DTLS memory use (CVE-2026-95690).
  Kyorux does not use DTLS.
- **Security:** backport to the bundled libexpat 2.11.0 the fixes that upstream
  merged after that release: CVE-2026-154165 (out-of-bounds write),
  CVE-2026-137992 and CVE-2026-141595 (excessive CPU use), CVE-2026-141596,
  CVE-2026-139881 and CVE-2026-137951. No libexpat release has them yet.
  Kyorux and its bundled plugins only read XML from AWS STS. Custom Lua plugins
  that parse XML from clients with `lxp` were exposed to the two CPU issues.
- `kyorux-oidc` shares its credential in `kong.ctx.shared.kyorux_oidc.credential`,
  so that other plugins can check that the claims and groups belong to the
  credential of the request.

## 1.0.3 - 2026-12-27

- `request-transformer`, `proxy-cache` and `bot-detection` now process all
  request headers and query arguments, including those beyond
  `lua_max_req_headers` / `lua_max_uri_args` (default 100), instead of a
  truncated view.

## 1.0.2 - 2026-12-22

Includes the changes prepared for 1.0.1, which was not published.

- **Security:** update the Wolfi runtime base to glibc 2.44-r38 for
  CVE-2026-136270 on amd64 and arm64.
- Improve atc-router parsing robustness for `router_flavor = expressions`.
  The parser accepts grammar-defined whitespace in `not in` and reports
  parsing failures as validation errors. Applied as a patch to atc-router
  1.6.2 (`build/openresty/atc_router/patches/`).
- Harden `proxy-cache` by isolating authenticated identities, requiring explicit
  shared-cache directives for Authorization requests by default, and skipping
  cookie-setting responses by default. Requests populate fresh cache entries
  after upgrading to the new cache format.
- Harden HTTP and stream router cache keys across all router flavors so cached
  lookups preserve route selection and distinguish repeated request values.
- The Kyorux Helm chart includes its pinned ingress 0.24.0 dependency tree.
  Build it locally without a chart repository and install published releases
  from GHCR as signed OCI charts.
- `azure-functions` and `ai-response-transformer` rebuild request framing and
  connection headers from the forwarded body. A request body that does not fit
  in memory now gets a 413 response instead of being forwarded empty.
- `oauth2` issues `client_credentials` tokens only to confidential clients that
  present a valid secret, as RFC 6749 section 4.4 requires. Public clients
  receive `unauthorized_client`.
- `POST /status/ready` accepts changes only from the local node. A drain expires
  after one hour unless `kong drain --ttl` sets another duration (`0` keeps it
  until resumed), and `kong drain --resume` restores normal readiness.
- Authentication plugins and `acl` treat hyphens and underscores as equivalent
  when they set or clear consumer, credential and group headers.
- Harden `kyorux-oidc` session coordination with a larger configurable logout
  record dictionary (16 MB), a configurable per-subject login rate limit, and
  local session cleanup even when logout recording fails.
- Harden the Kyorux Helm chart by requiring Admin API token authentication and
  Secret references by default. Add an optional Admin API NetworkPolicy.
- Fix bounded PostgreSQL readiness probes to reuse healthy connections, respect
  query concurrency limits, and share the in-flight database check result across workers.
- Fix `kyorux-oidc` logout to redirect to the provider when local logout
  recording fails and report partial logout.
- Fix the Helm chart's default KyUI image to use the published 1.0.2 release.
- Harden read-only Admin API redaction for legacy credential fields, ACME
  storage credentials, transformer values, healthcheck headers and configured
  Lua source. Require `rw` access to raw cache, ACME storage and session values.
  Mask the request debugging token in configuration output.
- `grpc-gateway` and `grpc-web` support proto3 `optional` fields in JSON
  transcoding. For fields declared `optional`, both plugins distinguish an
  omitted field from an explicit default value such as `false`.
  [Kong issue #14421](https://github.com/Kong/kong/issues/14421).
- The default proxy access log records the original request path without the
  query string when nginx redirects a request to Kong's error handler.
  See [Kong issue #12822](https://github.com/Kong/kong/issues/12822).
- The OpenTelemetry plugin can mark the server span as `ERROR` for HTTP 5xx
  responses when `config.set_server_span_status_on_5xx` is enabled. It defaults
  to `false` and preserves existing `OK` and `ERROR` span statuses.
  [Kong #13776](https://github.com/Kong/kong/issues/13776).
- The Kyorux Helm chart offers [optional PostgreSQL probes](charts/kyorux/README.md#postgresql-gateway-probes).
  Liveness checks the local nginx process. Readiness allows PostgreSQL
  4000 ms within a 5-second probe. Existing probe settings and `pg_timeout`
  are unchanged by default. See [Kong issue 13680](https://github.com/Kong/kong/issues/13680).
- Rate limiting with `config.limit_by = path` supports the optional
  `config.path_mismatch = skip` setting to skip requests whose canonical
  path differs from the canonical form of `config.path`. The default,
  `fallback`, retains the existing client-IP rate limiting for non-matching paths.
  [Kong issue #10672](https://github.com/Kong/kong/issues/10672),
  [discussion #13686](https://github.com/Kong/kong/discussions/13686).
- Harden rate limiting in `path_mismatch = skip` mode by sharing the
  configured path's quota across equivalent path spellings.
- Harden `kyorux-oidc` identity and token forwarding headers by treating
  hyphens and underscores as equivalent in header names.

## 1.0.0 - 2026-12-17

First Kyorux OSS release, based on Kong Gateway OSS 3.9.4.

- **Security:** the oauth2 plugin consumes an authorization code atomically
  before issuing a token (PostgreSQL `DELETE ... RETURNING`). Before, two
  concurrent exchanges of the same code could both read it and each receive a
  token, so a code was not strictly single-use. Now exactly one exchange gets
  the token and the others get Kong's usual `invalid_request` / `Invalid code`
  response. See `docs/compatibility.md`.

- **Security:** backport the nginx 1.31.11 fixes (9 December 2026) that apply
  to the modules Kyorux builds: CVE-2026-141128 (a worker crash on TLS 1.3
  connections switching to keepalive with a pending write, reachable by any
  client on a TLS listener), CVE-2026-137663 (use-after-free when a subrequest
  is created while the request body is discarded), CVE-2026-141132 (buffer
  overflow with `underscores_in_headers`, on by default in Kong's template,
  when proxying to FastCGI, SCGI or uwsgi, which Kyorux does not do by
  default) and CVE-2026-141133 (`$document_root` disclosure when `root` or
  `alias` use variables; Kyorux's templates do not). CVE-2026-141135 (HTTP/3)
  and CVE-2026-141138 (`ngx_http_mp4_module`) do not apply: neither module is
  built.

- Request headers that a client lists in `Connection` (hop-by-hop) are removed
  when the request arrives, before routing and plugins run, instead of after
  the plugins, so they no longer remove headers set during the request.
  `Host`, `Connection`, `Content-Length` and `Transfer-Encoding` listed there are
  no longer removed, so a request body a plugin rewrote keeps its framing. See
  `docs/compatibility.md`.
- The container entrypoint no longer inlines `KONG_KYORUX_ADMIN_AUTH_TOKENS_FILE`
  into `kyorux_admin_auth_tokens`. Kyorux reads the file itself, so tokens files
  with comments or several tokens start correctly, and `kong health` (the
  image's health check) no longer fails with "duplicate token name" (#260).
- Add a Kyorux Helm chart for Kubernetes with an internal TLS Admin API
  Service, optional KyUI, and a migration path from Kong ingress 0.24.0.
- Gate release image promotion on complete, checksum-bound upgrade/recovery
  evidence and the other maintainer's final-head PR approval. Promote the tested
  OCI index without rebuilding. Add maintainer withdrawal, rehearsal/report and
  customer upgrade/recovery procedures (#127).
- Identify native packages as `kyorux-oss` and use independent Kyorux OSS
  versions for package and image metadata. The first release is `1.0.0`,
  based on Kong OSS 3.9.4. Keep Helm's `image.effectiveSemver` at `3.9.4`
  for Kyorux version tags.
- Rename the Debian CI artifact to `kyorux-oss-deb-amd64`. Validate release
  tags against the version in `.requirements` before publication.
- Identify ordinary development images with a `-dev+<SHA>` OCI version.
  Explicit candidate and tag builds retain the source version and verify
  the actual Debian package version before assembling the image.
- PostgreSQL cluster polls look back at least one second to catch cache
  invalidations from transactions that commit just after a poll.
- DB-less `POST /config?check_hash=1` retries worker notification when a
  previous import saved the same configuration but failed to notify workers.
- In eventual consistency mode, workers retry failed reads for queued upstream
  create events and process the remaining events in order after recovery.
- `kyorux-oidc` preserves the scopes of Microsoft Entra ID browser logins
  when refreshing their tokens, so Microsoft renews the token for the
  configured API without asking the user to sign in again.
- Raise `lua_ssl_verify_depth` from 1 to 3 so Lua TLS clients can verify
  longer certificate chains against the configured CA store. `kyorux-oidc`
  logs provider certificate verification failures with the host and port,
  TLS error and settings to check. Provider URLs with embedded user info are
  rejected in configuration and discovery. The default outage response
  remains HTTP 503.
- `kyorux-oidc`: with `introspection_cache_ttl: 0`, requests that carry the
  same token no longer wait for one another; each asks the provider, as with
  both introspection TTLs at `0`. Inactive answers are still cached for
  `introspection_negative_ttl`.
- Reject raw fragment delimiters in `proxy_server` credentials. Encode a literal
  hash in a proxy password as `%23`.
- Fetch runtime image dependencies directly from the public Wolfi repository
  to avoid failures following package download redirects.

### Rename
- **Product renamed Kyoru -> Kyorux.** All `kyoru_*` settings are now
  `kyorux_*`, `KONG_KYORU_*` is now `KONG_KYORUX_*`, `kong kyoru` is now
  `kong kyorux` and the `X-Kyoru-Actor` header is now `X-Kyorux-Actor`.
  The image moved to the Kyorux organization. Earlier images are no longer
  updated.
  Credentials encrypted by earlier builds cannot be read (new ciphertext
  prefixes and key derivation salt).

### Security
- Update bundled OpenSSL from 3.5.9 to [3.5.10](https://github.com/openssl/openssl/releases/tag/openssl-3.5.10)
  for low-severity fixes in TLS, certificate handling and cryptography.
- The Wolfi runtime image now installs system OpenSSL libraries at
  4.0.4-r0 or later to fix CVE-2026-107494 and CVE-2026-124709. The
  gateway continues to use its bundled OpenSSL 3.5 libraries.
- **PCRE2 10.48 → 10.49** (security-only release) and **libexpat 2.10.0 →
  2.11.0**. PCRE2 10.49 fixes an out-of-bounds write with an
  attacker-controlled pattern (GHSA-r9hj-j2rw-4q3m); it needs a growable JIT
  stack, which Kyorux does not configure, so the shipped build was not
  exposed. libexpat 2.11.0 fixes CVE-2026-134703 (isolated UTF-16 high
  surrogates reach character data and default handlers),
  CVE-2026-124317 (needs `XML_SetUnknownEncodingHandler`, which no shipped
  code calls) and CVE-2026-128241 (in `xmlwf`, which Kyorux does not build),
  and restores `-fno-strict-aliasing` against miscompilation. libexpat is
  used by `lua-resty-aws` through `luaexpat`.
- Read-only Admin API responses now mask GCP service account JSON and
  configured header values in HTTP Log, OpenTelemetry and Request Transformer.
  Header names and unrelated settings remain readable.
- **NGINX2Root and the November 2026 nginx advisories patched in nginx
  1.25.3** (fixed upstream in nginx 1.30.7 / 1.31.9):
  CVE-2026-123007 (HTTP/2 flow control memory corruption, unauthenticated
  RCE, public PoC) and CVE-2026-123633 (HTTP/2 use-after-free), as in Kong
  3.9.5; plus, **not fixed in Kong 3.9.5**: CVE-2026-118899 (infinite loop
  reading the request body over TLS 1.3), CVE-2026-123634 (resolver
  use-after-free), CVE-2026-123640 (stream `ssl_preread`) and
  CVE-2026-125283 (`alias` with `try_files`). Not applicable: HTTP/3
  (CVE-2026-121810) and mail (CVE-2026-113425) are not built,
  CVE-2026-120993 and CVE-2026-120967 do not affect nginx 1.25.3.
- **CVE-2026-97629 (session forgery with TLS session tickets) patched in nginx
  1.25.3**, not fixed in Kong 3.9.5. Kong's defaults (`ssl_session_tickets = on`
  with a shared session cache) use nginx's automatic ticket key rotation, which
  left one key slot uninitialized: a crafted ticket could resume a session that
  was never negotiated. Also patched, for custom nginx templates:
  CVE-2026-15176 (`alias` with `rewrite`) and CVE-2025-23419 (TLS 1.3
  cross-SNI session resumption with client certificates). Backports of nginx
  1.30.6 and 1.26.3.
- **CVE-2026-1642 (SSL upstream injection) patched in nginx 1.25.3**, not
  fixed in Kong 3.9.5: a backend, or an attacker on the path to it, could get
  a plain-text response accepted on an HTTPS upstream connection before the
  TLS handshake. Backport of nginx 1.28.2 (784fa05025, 6df8054cb2), which
  also fixes a use-after-free with gRPC on the next upstream.
- **OpenSSL 3.2.3 → 3.5.9 LTS.** The 3.2 branch is out of support.
- **5 Nginx CVEs patched in OpenResty 1.25.3** that Kong only fixed on `master`
  (Kong/kong@94b6c2950): CVE-2026-42055, CVE-2026-48142, CVE-2026-42533,
  CVE-2026-60005, CVE-2026-56434.
- **libexpat 2.6.4 → 2.10.0** and **PCRE2 10.44 → 10.48**. libexpat 2.10.0 fixes
  CVE-2026-113351, CVE-2026-115506, CVE-2026-117610 and CVE-2026-118370 (high)
  and, from 2.8.5 and 2.9.0, CVE-2026-93990, CVE-2026-102633 and
  CVE-2026-77214.
- **34 fixes backported from Kong `master`**, 7 of them security fixes
  (upstream connection pool TLS key, CORS empty `Origin`, vault certificates,
  socket permissions, TCP ip-restriction, schema validator).

### Features
- **OpenID Connect plugin `kyorux-oidc`** (bundled, Apache-2.0). Validates JWT
  access tokens against the provider's JWKS with key rotation or opaque
  tokens through introspection, requires scopes per route, maps tokens
  to consumers and `acl` groups, and logs browser users in with the
  authorization code flow (PKCE, cookie or Redis sessions, refresh, POST-only
  logout; one coordinated refresh per session, across nodes with Redis).
  Secure defaults: TLS verification on, no `none` or HMAC algorithms, issuer
  and audience always checked, tokens never forwarded or logged unless
  configured; 503 when the provider is unreachable. The login flow is
  implemented in the plugin on lua-resty-session. Shared Redis grants survive reads near expiry,
  refreshed sessions recheck logout, and idle activity updates the identity
  cookie at second resolution. See the [OIDC guide](docs/guides/oidc.md).
  A logout from another site is refused with 403 before the session is
  opened: `POST <logout_path>` with `Sec-Fetch-Site` other than `same-origin`
  or `none`, or with an `Origin` (including `null`) that does not match the
  request's public origin, unless the origin is listed in the new
  `logout_allowed_origins`. From `trusted_ips`, `X-Forwarded-Host`,
  `-Proto` and `-Port` give the public origin, and lists or repeated values
  are refused; otherwise the `Host` header is used. The scheme is compared
  only when the gateway knows it (TLS on the connection or a trusted
  `X-Forwarded-Proto`), so a load balancer that terminates TLS works without
  extra settings. Requests with neither header are accepted as before.
- **Admin API authentication** (off by default). Tokens with `ro`/`rw` roles
  (`Kong-Admin-Token` or `Authorization: Bearer`, compatible with KIC and
  decK), hashed configuration, initial token from a secrets manager via
  environment variable, JSON audit log, CORS hardening, `kong kyorux
  admin-token` helper. An Admin API exposed without authentication logs a
  warning (`kyorux_admin_exposure = error` to refuse to start).
- **Credential encryption at rest, phase 1 (key-auth).** Optional. `encrypt`
  mode (default): deterministic AES-256-SIV, decK compatible. `hash` mode: HMAC
  blind index, not reversible.
- **TLS to PostgreSQL: SNI and client certificates.** With `pg_ssl = on`,
  Kyorux sends `pg_host` as TLS SNI (Kong sends none, so SNI-routing proxies
  and managed services such as Neon fail, Kong/kong#14989). New
  `pg_ssl_cert` / `pg_ssl_cert_key` (and `pg_ro_*`) present a client
  certificate (mutual TLS); these settings are documented for Kong Enterprise
  but do nothing in Kong OSS (Kong/kong#14956). Both work for the CLI
  (`kong migrations`) and at runtime.

### Hardened defaults
- **Secure plugin defaults, with a Kong compatibility switch.** `jwt` verifies
  `exp` by default (Kong accepted expired tokens forever).
  `kyorux_plugin_defaults = kong` restores Kong's plugin defaults.
- **No credentials in URLs by default.** `key-auth` ignores `?apikey=` and
  `jwt` ignores `?jwt=` unless configured.
- **Credentials are not forwarded to the upstream** (`hide_credentials = true`
  in `key-auth`, `basic-auth`, `hmac-auth`, `oauth2`, `ldap-auth`); the
  upstream still gets the consumer headers.
- **Stronger `hmac-auth`**: no SHA-1 by default, and new
  `require_signed_date` / `require_signed_target` (on by default) so a
  signature cannot be replayed with a new date or reused for another path.
  With `require_signed_date`, the age check (`clock_skew`) applies to every
  signed date header, so a fresh unsigned `Date` or `X-Date` cannot revive an
  old signature.
- **Request bodies limited to 100m** (`nginx_http_client_max_body_size`; Kong:
  unlimited). Set it to `0` to restore Kong's behavior.
- **Read-only Admin API tokens never see secrets.** Credentials, certificate
  keys and secret plugin settings are returned as `<redacted>` to `ro`
  tokens; `GET /config` and the proxy-cache endpoints are denied to them.
  Responses that are not JSON (for example from third-party plugin
  endpoints) are withheld from `ro` tokens, except Prometheus `/metrics`.
  `rw` tokens are unchanged.
- **Access logs keep credentials out.** The proxy access log no longer records
  the query string (`kyorux_access_log_query = on` restores Kong's format); the
  Admin API access log records the route pattern instead of the raw path.
- `anonymous_reports = off` and `admin_gui_listen = off`.

### Documentation
- **[Migration guide from Kong 3.x](docs/guides/migrate-from-kong.md).**
- **[Admin API reference](https://kyorux.com/api/)** for the routes served by
  Kyorux. It includes Kyorux token authentication, roles and secret redaction
  and omits the Wasm endpoints.

### Fixes
- **Wolfi images start with the libyaml ABI used by the Debian package.**
  The image installs the library required by the Lua YAML module, including
  when Wolfi's default YAML package changes ABI.
- **Lost worker events no longer leave stale configuration.** When the
  worker events queue overflows (large syncs), Kong drops events silently and
  workers keep the previous routes, plugins, cached credentials and upstream
  targets until a restart (Kong/kong#14997). In traditional mode the other
  nodes can miss the change too, because the lost event is the one that would
  have broadcast it. Kyorux detects every drop (send and receive side, the
  latter through a small lua-resty-events patch) and logs a warning. The node
  then purges its shared caches, every worker flushes its own caches and
  rebuilds its balancers, and the other nodes are told to do the same through
  the database. During a burst of drops this happens at most once per second
  per node. Tested with two nodes: a new route, a revoked credential and a
  removed target are picked up by every worker of both nodes within
  3 seconds. New `kyorux_worker_events_max_queue_len`.
- **Go plugins work again.** With a go-pdk plugin loaded, `GET /` on the
  Admin API returned 500 on worker 0 (always with one worker), which broke
  KIC and decK since Kong 3.9.0. Backport of Kong/kong#14111, which Kong only
  ships in 3.10 (Enterprise). (Kong/kong#14260)
- **DB-less configuration stays readable after a failed LMDB commit.** If a
  rejected configuration specifies a different default workspace, the gateway
  keeps serving entities from the active workspace.

### Changes
- **`kyorux-oidc` reads provider answers with stricter framing.** A
  `Content-Length` must be one decimal number: a negative one made the
  HTTP client loop forever and hang the worker. An interim (1xx) answer is
  an error and its connection is closed instead of pooled, so a later call
  never reads an earlier call's answer. A JWKS must list its keys in an
  array, and a document that cannot be stored no longer deletes the cached
  one. Provider URLs with whitespace or control characters are rejected,
  endpoint URLs are logged as scheme, host and port only, the discovery and
  JWKS cache keys encode the TLS and proxy settings unambiguously (the
  first call after the upgrade fetches the documents again), and connect,
  the TLS handshake and each send now start from the time left in the
  call.
- **`kyorux-oidc` refresh and logout edge cases.** A refreshed ID token
  signed with a key the node has not fetched yet (right after a provider
  key rotation) no longer ends the login: the refresh backs off. A request
  whose refresh failed while the login was logged out is refused instead
  of going on with the earlier identity, and the tokens of a refresh that
  finds the login logged out are revoked when `revoke_tokens_on_logout` is
  set. With Redis storage, saving a record and retiring the one it replaces
  is one atomic script, records are capped at the login's deadline at the
  write and not stored once it has passed, a route with a shorter timeout no
  longer shortens the session record for the others, and the refresh lock's
  expiry is counted from when it was taken, with a best-effort release when
  its reply is lost.
- **`kyorux-oidc` shared state capacity.** Refresh locks of cookie-stored
  sessions move to a new `kyorux_oidc_locks` shared dictionary (1 MB, added
  when the plugin is loaded), so a `kyorux_oidc_state` full of logout
  records no longer stops refreshes unless a custom nginx template leaves
  the new dictionary out; the guide now counts re-logins and
  rejected refreshes among the records and says what fails when it is full.
  A JWKS or discovery refresh whose response is byte-identical to the
  stored one keeps its generation, so refreshes forced with random `kid`s
  no longer drop the bearer cache while the provider serves the same
  bytes (after the first refresh following the upgrade). Used login states are kept until about when their pending login
  expires instead of a fixed 5 minutes, and a callback that resumes after
  its pending login expired is refused; an inactive introspection answer
  with both TTLs at 0 replaces an answer cached under the earlier TTLs; a lease is checked again after reading its TTL; the
  per-worker outage log throttle is bounded. **Upgrade note:** with
  cookie sessions, an in-place upgrade into this version followed by
  `kong reload` can let old and new workers refresh the same login at once,
  and a provider that rotates refresh tokens then ends it (the user logs in
  again). Use `kong restart` for that one upgrade; replacing a container or
  pod needs nothing (see the OIDC guide, "Upgrading to the refresh lock
  dictionary").
- **`kyorux-oidc` identity mapping and shared sessions.** With
  `consumer_claim`, the first claim present is the only one looked up, as
  documented: a present claim that is empty, a boolean, an array or an
  object no longer falls through to the next claim. Scope strings are split
  on spaces only (RFC 6749), not on tabs or line breaks. The anonymous
  consumer no longer inherits groups another plugin set earlier on the
  request without authenticating it. A logout whose session cookie does not
  open logs a warning, and the guide lists `session_secret`,
  `session_storage` and the Redis server and database among the settings
  login and logout routes must share. `extra_auth_params` such as
  `acr_values` or `max_age` are documented as requests to the provider,
  not checked.
- **`kyorux-oidc` applies its configuration rules when a secret is a vault
  reference.** Kong skips an entity check when one of its fields holds a
  vault reference; the plugin's checks listed `client_secret` and
  `session_secret`, so a `{vault://...}` secret skipped every rule (audiences
  required with `bearer` and `introspection`, https provider URLs, header
  destinations, PKCE for public clients, `redirect_uri` shape). The secret
  rules now have checks of their own. At runtime the plugin runs the main
  rules again once per configuration: one that breaks them (stored through
  this bug, or before a rule existed) refuses every request with 500 and
  logs the rule. That check leaves out the secret rules (a short resolved
  session secret is refused where it is used, a short fallback is logged
  and ignored) and the plugin's `protocols`. A configuration without audiences also accepts no bearer or
  introspected token, every provider URL is checked again before a call, a
  configured logout URL that fails the URL rules is not used, and loopback
  provider URLs bypass the proxy when the issuer is on loopback too. Headers
  the proxy sets itself (`X-Forwarded-For`, `X-Forwarded-Proto`, `X-Forwarded-Host`, `X-Forwarded-Port`, `X-Forwarded-Path`, `X-Forwarded-Prefix`, `X-Real-IP`, `Via`, `Connection`, `Upgrade`, `TE`, `Keep-Alive`, `Expect`, `Content-Length`, `Transfer-Encoding`, `X-Kong-Request-Id`, `Host`, `Proxy`, `Proxy-Connection`) cannot be `upstream_headers`,
  `forward_access_token` or `forward_id_token` destinations. **Upgrade
  note:** in DB-less mode the whole declarative configuration is
  validated whenever one is loaded, so a declarative file or
  `POST /config` with one such plugin configuration is refused (`kong start`
  with it fails, `POST /config` answers 400, a `kong reload` does not take
  effect); in hybrid
  mode with full sync (the default) a data plane rejects every new
  configuration that contains it and keeps its previous one. Find them
  before upgrading: run `kong config parse` with the new version on the
  declarative file (DB-less), or on a `kong config db_export` of the
  database (traditional and hybrid).
- **`kyorux-oidc` checks provider URLs on the host the HTTP client uses.**
  The host of a configured or discovered provider URL is now read with the
  authority ending at the first `/`, `?` or `#`, as the HTTP client reads
  it, so `http://idp.example.test?x=@127.0.0.1` no longer passes the
  loopback rule for plain HTTP with `ssl_verify` off. Provider URLs with a
  fragment, or whose host is not a plain `host[:port]` (raw non-ASCII
  names, a port of 0, above 65535 or empty), are rejected.
- **`kyorux-oidc` provider presets and logout.** The optional `provider`
  setting fills omitted fields and rejects introspection for providers
  without RFC 7662. The `cognito` preset reads the audience from
  `client_id` and groups from `cognito:groups`. Its logout sends
  `client_id` and `logout_uri` and revokes refresh tokens when enabled.
  Configure `logout_redirect_param`, `logout_client_id_param`,
  `logout_id_token_hint` and `revoke_token_types` to override those
  behaviors. Explicit `end_session_endpoint` and `revocation_endpoint`
  override discovery. Revocation logs `unsupported_token_type` at info
  level and logout proceeds. Leave `audience_claim` unset to use a preset
  default. In hybrid mode, upgrade data planes before the control plane.
- **`kyorux-oidc` caches verified JWT bearer tokens per worker.** Repeated
  tokens can skip signature verification for up to `jwt_cache_ttl` seconds
  (default 60, `0` disables it), capped at the token's `exp`. A stored JWKS
  refresh invalidates prior verifications. Claims, scopes and consumer
  mapping still run on every request.
- **`kyorux-oidc` reuses connections after chunked provider answers.**
  Providers that answer `Transfer-Encoding: chunked` (some hosted providers,
  Go based servers once an answer passes 2 KB, proxies that compress) cost a
  new connection and TLS handshake per call, because lua-resty-http does not
  check the end of a chunked body. The plugin now checks the chunked framing
  itself, reads and drops trailer fields within the same size and time
  limits, and reuses the connection only after a correctly framed end. A
  malformed chunked answer, accepted before, is now an error (see
  docs/compatibility.md). A reused connection that the provider closed while
  idle is retried once on a new connection for discovery, JWKS and
  introspection, with a `notice` log line. The code exchange, refresh and
  revocation always use a new connection and are never retried, so a login
  after an idle pause no longer fails behind a proxy that drops idle
  connections. Chunk-size lines no longer count against the 64 KB header
  budget.
- **Response headers match Kong's defaults.** The gateway sends server and
  latency tokens along with `X-Kong-Request-Id`. Deployments migrating from
  earlier Kyorux builds can set `KONG_HEADERS=x-kong-request-id` for the
  request ID alone or `KONG_HEADERS=off` to suppress built-in response
  tokens.
- **OpenResty 1.25.3.2 -> 1.31.8.1** (nginx 1.31.8, ngx_lua 0.10.32,
  LuaJIT 2.1-20261023, lua-resty-core 0.1.35). Kong 3.9 stays on 1.25.3 and
  Kong `master` on 1.27.1; Kyorux now follows upstream OpenResty instead.
  The patch set goes from 57 to 33 files: 14 nginx CVE backports and 16
  nginx/ngx_lua/stream fixes are part of the new release, and Kong's dynamic
  keepalive patches are replaced by the native cache; the November 2026 nginx
  advisories are applied as the official nginx 1.31.9 commits, now including
  CVE-2026-120967 (stream client certificates and SNI) and CVE-2026-120993
  (PROXY protocol v2 with dynamic certificates), which affect nginx 1.31.
  Both nginx 1.31.10 TLS write-loop fixes are also backported (CVE-2026-132779).
  The three nginx CVEs backported to 1.25.3 (CVE-2026-97629,
  CVE-2026-15176, CVE-2025-23419) are part of nginx 1.31.8.
  Kong's PDK function `kong.client.tls.disable_http2_alpn()` is kept by
  porting its patch (Kong `master` dropped it; in Kong 3.9.4 OSS nothing in
  core calls it, so it serves custom code in the `client_hello` phase). OpenResty's bundled lua-resty-openssl
  and lua-resty-rsa are not built, so `resty.openssl` stays at the rockspec's
  version. See [migration guidance for plugin defaults](docs/guides/migrate-from-kong.md#6-hardening-changes-in-plugin-defaults)
  and the full [gateway compatibility notes](docs/compatibility.md).
  - **Upstream keepalive** uses ngx_lua's native cache (`balancer_keepalive`)
    instead of Kong's patch: idle connections of all pools share one cache
    per worker, which enforces a shared total, not a per-pool limit.
    `upstream_keepalive_pool_size` keeps its name and default (0 still turns
    keepalive off) but no longer sizes anything: the new
    `kyorux_upstream_keepalive_max_idle` sizes the cache
    (`auto`: half of `worker_connections`, at most 4096; nginx's 512 when
    `worker_connections` is not set). With 1,000 backends 4096 keeps
    evicting: `kyorux_upstream_keepalive_max_idle = 8192` measured +3 % HTTP
    and +8 % HTTPS there; the default stays conservative because idle
    sockets use worker slots, file descriptors and memory on both sides. A first version used the pool size (512) as the
    shared total: with 1,000 backends it lost up to 74 % of throughput to
    reconnections; with the `auto` sizing it performs like Kong 3.9.4 and
    `main` in every throughput benchmark (same run: -3.4 % to +4.4 % against
    Kong 3.9.4, -5.2 % to +6.5 % against `main`). Pools are still keyed by
    address, port, SNI and the service's TLS settings. A zero idle timeout still disables the idle
    timer, and cached TLS connections retain one copy of their long pool key.
    A warning ("upstream keepalive cache full", at most once per minute per
    worker) reports a cache that keeps closing idle connections.
    A custom `nginx.conf` with its own `upstream kong_upstream` block needs
    `balancer_keepalive` (Kyorux warns at start when it is missing; ngx_lua's
    default is 32 per worker). When such a template sets `worker_connections`
    itself, `auto` caps the cache at half of it, and Kyorux warns when it
    cannot read that value (an `include`). The pool name is never used as
    the upstream TLS name, whatever the template (as in Kong 3.9).
  - nginx 1.29.7 turned the upstream `keepalive` cache on by default. That
    cache matches connections by address only, so it would share TLS
    connections between services with different SNI, CA or client
    certificate. Kyorux patches the default back to off (an explicit
    `nginx_upstream_keepalive` still enables it, as in Kong 3.9).
  - Other nginx changes since 1.25.3 that clients may notice: HTTP/2
    requests with `Connection`, `Keep-Alive`, `Proxy-Connection`,
    `Transfer-Encoding`, `Upgrade` or a `TE` other than `trailers` are
    rejected (1.31.0); a bare LF in chunked bodies is an error and `Host` /
    `:authority` are validated per RFC 3986 (1.29.4); HTTP/2 and gRPC
    response headers from upstreams are limited by `proxy_buffer_size` /
    `grpc_buffer_size` (1.31.3); upstream TLS 1.0/1.1 are off by default
    (1.27.3; OpenSSL 3.5 already refused them at its default security
    level).
- **lua-resty-openssl 1.6.4 -> 1.10.0, lua-resty-session 4.1.5 -> 4.2.0 and
  lua-resty-jwt 0.2.3 -> 0.4.0**: OpenResty 1.31.8 support and
  security fixes. No default behavior changes; details in
  the [gateway compatibility notes](docs/compatibility.md).
- **Lua dependency updates.** Updated: lua-resty-openssl 1.6.4 (EC/JWK fixes,
  nginx >= 1.27 support), lua-resty-healthcheck 3.1.2 (active probes over
  HTTP/1.1 with fallback: probes to HTTP/1.1-only upstreams used to do
  nothing), lua-resty-acme 0.16.0 (more reliable certificate issuance),
  lua-resty-session 4.1.5 (Redis cluster auth, FIPS; cookies interoperate with
  Kong 3.9). Kept at Kong 3.9's versions: lua-resty-http 0.17.2 (0.18 fails
  POST/PUT/PATCH without a body and forwards the client's `traceparent` to
  upstream calls), luasocket 3.0-rc1 (3.1 creates `socket.tcp()` descriptors
  lazily, so `setoption()` before `bind()` fails), penlight 1.14.0, lyaml 6.2.8.
- **Wasm (WasmX) removed** from default builds. `wasm = on` fails at startup
  with a clear message.
- **Kong Manager is not shipped** (`skip_webui` by default).
- Kyorux builds from source and ships a non-root **Wolfi** image without
  compilers, scanned with Trivy and accompanied by an SBOM.
