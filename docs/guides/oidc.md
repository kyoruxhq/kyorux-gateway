# OpenID Connect with the kyorux-oidc plugin

`kyorux-oidc` is Kyorux's bundled OpenID Connect plugin, Apache-2.0 like the
rest of the gateway. It does two jobs:

- **Protect APIs** (resource server): validate JWT access tokens against the
  provider's JWKS, with key rotation, or opaque tokens through introspection;
  require scopes per route; map tokens to consumers and groups.
- **Log users in** (browser): authorization code flow with PKCE, a session
  cookie, token refresh and logout.

It is enabled with `plugins = bundled` like every other bundled plugin. The
design and every setting are in the [spec](../specs/kyorux-oidc.md).

See [verified provider integrations](#verified-provider-integrations) for
the browser and API flows exercised with each identity provider.

For step-by-step configuration, use the [shared setup](#shared-setup-for-provider-examples)
and choose [Auth0](https://kyorux.com/docs/guides/oidc-auth0/),
[Okta](https://kyorux.com/docs/guides/oidc-okta/),
[Microsoft Entra ID](https://kyorux.com/docs/guides/oidc-entra/),
[Keycloak](https://kyorux.com/docs/guides/oidc-keycloak/) or
[Amazon Cognito](https://kyorux.com/docs/guides/oidc-cognito/).

## 1. Protect an API with JWT access tokens

The smallest configuration names the issuer and the audience your API
accepts:

```yaml
_format_version: "3.0"
services:
  - name: orders
    url: http://orders.example.com:8080
    routes:
      - name: orders
        paths: [/orders]
        plugins:
          - name: kyorux-oidc
            config:
              issuer: https://idp.example.com/realms/acme
              audiences: [orders-api]
              required_scopes: [orders:read]
```

What happens on each request:

1. The token is read from `Authorization: Bearer ...` only, never from the
   query string.
2. The provider's discovery document and JWKS are fetched once and cached in
   the `kyorux_oidc` shared dictionary, which Kyorux adds automatically.
3. The signature is checked with an asymmetric algorithm from
   `allowed_algs` (`RS256`, `PS256`, `ES256` by default; HMAC and `none` are
   never accepted). Then `iss`, `aud`, `exp`, `nbf` and `iat` are checked with
   30 s of leeway.
4. Without `orders:read` in `scope` (or `scp`), the answer is 403 with
   `WWW-Authenticate: Bearer ..., error="insufficient_scope"`.
5. The `Authorization` header is removed before the request reaches the
   upstream (`hide_credentials`).

With `anonymous` set, failed authentication falls back to the anonymous
consumer, but a missing scope (403) and a provider outage (503) never do.
Groups another plugin set earlier on the request without authenticating it
are dropped: `acl` then uses the anonymous consumer's own groups.

Responses: 401 without or with an invalid token, 403 for a missing scope,
and **503** when the provider cannot be reached and nothing is cached
(`provider_unavailable_status`). An outage never looks like a bad
credential.

Connections to the provider are reused, for answers framed with
`Content-Length` and for correctly framed chunked answers alike. When the
provider or a load balancer in front of it closes an idle connection just
as the plugin reuses it, discovery, JWKS and introspection calls are sent
once more on a new connection, within the same call time (see
[Troubleshooting](#5-troubleshooting) for the log lines). The code exchange,
refresh and revocation always use a new connection, closed afterwards, and
are never sent twice. A malformed chunked answer is an error
(`malformed chunked body` in the log).

### Key rotation

When a token arrives with an unknown `kid`, the plugin refreshes the JWKS
once, at most every `jwks_refresh_min_interval` seconds (30 by default), so
tokens with random `kid`s cannot turn the gateway into a load generator
against the provider. Otherwise the JWKS is refreshed every
`jwks_cache_ttl` seconds (1 hour). If the provider is down, the last JWKS
keeps working for up to 24 hours.

Each worker caches successful bearer JWT verifications for up to
`jwt_cache_ttl` seconds (default 60), capped at the token's `exp`. Claims
(including time checks with `leeway`), scopes and consumer mapping run on
every request. Each stored JWKS refresh whose response differs from the
stored one invalidates earlier verifications, including on other workers on
the same node; a byte-identical response keeps them (except the first
refresh after upgrading from a version without #228). A removed key stops being
accepted once the gateway stores the new set. Each worker holds up to
10,000 entries across plugin configurations, keyed by a SHA-256 digest of
the token (the token itself is not kept), with up to 4 KiB of claims per
entry. Tokens with larger claims, tokens without `exp` and tokens accepted
during expiry leeway receive full verification on every request. Set
`jwt_cache_ttl: 0` to verify every signature and keep no verifications in
this cache.

### Opaque tokens and revocation: introspection

```yaml
config:
  issuer: https://idp.example.com/realms/acme
  audiences: [orders-api]
  auth_methods: [introspection]
  client_id: gateway
  client_secret: "{vault://env/oidc-gateway-secret}"
  introspection_cache_ttl: 30
```

The answer must be active and carry one of your `audiences` (in `aud`, or
in `audience_claim`) and the `required_claims` (`exp` by default); a
provider that leaves them out of introspection answers is rejected. Active
answers are cached for `introspection_cache_ttl` seconds, never past
the token's `exp`, so a revoked token keeps working for at most that long.
Set it to `0` to ask the provider on every request; requests for the same
token then run in parallel. Inactive answers are cached separately, for
`introspection_negative_ttl` seconds (default `5`). With
`introspection_cache_ttl: 0` there is no lock: each time that cached answer
expires, the requests for the token that arrive during one provider call
each ask the provider, so a flood of one revoked token reaches it in short
bursts once per that period on each node. `auth_methods: [bearer,
introspection]` validates JWTs locally and introspects everything else;
`introspect_jwts: true` sends JWTs to introspection too.

### Consumers, groups and upstream headers

```yaml
config:
  issuer: https://idp.example.com/realms/acme
  audiences: [orders-api]
  consumer_claim: [azp]          # the client that obtained the token
  consumer_by: [username]
  groups_claim: groups           # used by the acl plugin
  upstream_headers:
    - { header: X-User-Id, claim: sub }
    - { header: X-User-Email, claim: email }
```

- With `consumer_claim`, the first claim present (absent and `null` claims
  are skipped) is looked up as a consumer `username` (or `custom_id`, `id`);
  a present claim that is empty, a boolean, an array or an object matches no
  consumer and the next claim is not tried. Plugins scoped to consumers, such as
  `rate-limiting`, then apply. No match gives 401 unless
  `consumer_required: false` or `anonymous` is set.
- `groups_claim` feeds the `acl` plugin's `allow`/`deny` lists without any
  consumer. When `consumer_claim` also maps a consumer, `acl` uses that
  consumer's ACL groups instead, unless you set
  `always_use_authenticated_groups: true` on the `acl` plugin.
- Headers in `upstream_headers` are always removed from the client's request
  first, so a client cannot set `X-User-Id` itself. The removal also covers
  `forward_access_token`, `forward_id_token`, and the identity headers owned
  by the plugin. Header names are matched case-insensitively with hyphens
  and underscores treated as equivalent. Each configured destination must
  be distinct under these rules. Unrelated headers retain their spelling,
  and the plugin writes its configured destinations as specified. Headers the
  proxy sets itself (`X-Forwarded-For`, `X-Forwarded-Proto`, `X-Forwarded-Host`, `X-Forwarded-Port`, `X-Forwarded-Path`, `X-Forwarded-Prefix`, `X-Real-IP`, `Via`, `Connection`, `Upgrade`, `TE`, `Keep-Alive`, `Expect`, `Content-Length`, `Transfer-Encoding`, `X-Kong-Request-Id`, `Host`, `Proxy`, `Proxy-Connection`), the consumer
  identity headers, `Authorization` (except
  for `forward_access_token`) and `Cookie` cannot be destinations.
- Other plugins can read `kong.ctx.shared.kyorux_oidc.claims`. An
  authentication plugin that runs later can replace the credential. Before you
  use the claims or `kong.ctx.shared.authenticated_groups`, check that
  `kong.ctx.shared.kyorux_oidc.credential` is the same table as
  `kong.client.get_credential()`.

### DB-less: machine-to-machine scopes per route

The plugin keeps no state in the database, so it works the same in DB-less
mode, in hybrid mode and with PostgreSQL. This complete DB-less file lets a
Keycloak service account read orders but not write them:

```yaml
# kyorux.yml
_format_version: "3.0"
services:
  - name: orders
    url: http://orders.example.com:8080
    routes:
      - name: orders-read
        paths: [/orders]
        methods: [GET]
        plugins:
          - name: kyorux-oidc
            config:
              issuer: https://keycloak.example.com/realms/acme
              audiences: [orders-api]
              required_scopes: [orders:read]
      - name: orders-write
        paths: [/orders]
        methods: [POST, PUT, PATCH, DELETE]
        plugins:
          - name: kyorux-oidc
            config:
              issuer: https://keycloak.example.com/realms/acme
              audiences: [orders-api]
              required_scopes: [orders:write]
```

Start the gateway with it. The environment variable names are the inherited
ones, kept for backward compatibility:

```bash
KONG_DATABASE=off KONG_DECLARATIVE_CONFIG=/etc/kyorux/kyorux.yml kong start
```

In Keycloak, create the client scopes `orders:read` and `orders:write`, offer
them to the service account's client as optional scopes, and add an audience
mapper that puts `orders-api` in its access tokens. Then:

```bash
TOKEN=$(curl -s https://keycloak.example.com/realms/acme/protocol/openid-connect/token \
  -d grant_type=client_credentials -d client_id=reporting -d client_secret=... \
  -d scope=orders:read | jq -r .access_token)

curl -i https://api.example.com/orders -H "Authorization: Bearer $TOKEN"          # 200
curl -i -X POST https://api.example.com/orders -H "Authorization: Bearer $TOKEN"  # 403, error="insufficient_scope"
curl -i https://api.example.com/orders                                            # 401
```

Notes for DB-less and hybrid deployments:

- Apply changes by reloading the file (`kong reload`) or with `POST /config`
  on the Admin API; decK files use the same format.
- Keep secrets (`client_secret`, `session_secret`) out of the file with vault
  references such as `{vault://env/oidc-client-secret}`.
- Each node caches discovery documents, JWKS and introspection results in its
  own memory; nothing is shared through the database or the control plane.
- Token values are never written to the logs. A rejected token is logged at
  `info` level with a 12-character hash prefix and the reason.

## 2. Log users in (browser)

Rehearse login, refresh and logout with your provider and session store before
production.

```yaml
config:
  issuer: https://idp.example.com/realms/acme
  auth_methods: [session, authorization_code]
  client_id: portal
  client_secret: "{vault://env/oidc-portal-secret}"
  redirect_uri: https://portal.example.com/callback
  session_secret: "{vault://env/oidc-session-secret}"   # 32+ bytes, same on every node
  logout_path: /logout
  post_logout_redirect_uri: https://portal.example.com/
  upstream_headers:
    - { header: X-User, claim: preferred_username }
```

Register `redirect_uri` (and `post_logout_redirect_uri`) at the provider. The
callback path is handled by the plugin and never proxied.

- ID tokens are verified like bearer tokens: an algorithm from
  `allowed_algs`, the provider's JWKS, `iss`, `exp`, `iat`, the `nonce` of the
  login, and `aud` containing `client_id`. Any other audience in the ID token
  must be listed in `audiences`, and with several audiences `azp` must be
  `client_id`.
- Unauthenticated `GET`/`HEAD` requests are redirected to the provider with
  PKCE (S256), `state` and `nonce`; other methods, and gRPC requests, get 401
  (`unauth_redirect_methods`). A login must come back within 5 minutes and
  each `state` works once. Pending logins are kept in a small separate
  cookie, never in Redis: up to three tabs that start a login one after
  another each complete theirs, but tabs that start it at the same instant
  (a browser restoring several tabs) keep only one, and the others' callback
  answers 401 (reloading them logs in). Only browser navigations are
  redirected; `fetch` and XHR requests (`Sec-Fetch-Mode` other than
  `navigate`) get 401.
- After login the browser returns to the page it asked for. Only relative
  paths on the same site, up to 512 bytes, are used, so the flow cannot redirect
  elsewhere.
- The route that matches `redirect_uri` must run the plugin: the callback is
  only handled there.
- The callback and `POST` to `logout_path` are always answered by the
  plugin, whatever else the request carries (a bearer token, another
  plugin's credential), and a failed callback never falls back to
  `anonymous`. If the token endpoint cannot be reached the callback answers
  503.
- The session is two cookies (`kyorux_oidc_<8 hex>` with the default
  `session_cookie_name: kyorux`, one per issuer, client and verification
  settings, and its tokens in `kyorux_oidc_<8 hex>_g`; HttpOnly, Secure,
  SameSite=Lax), encrypted with `session_secret`. With cookie storage the
  tokens travel in the browser's Cookie header: with large tokens raise
  `nginx_http_large_client_header_buffers` (8 KB per header line by
  default), or use Redis storage. Rotate the secret with
  `session_secret_fallbacks`. Every secret needs at least 32 bytes: a
  `session_secret` vault reference that does not resolve makes session
  requests fail with 500 instead of using a weak key, and fallbacks that do
  not resolve are ignored.
- Scopes are those the provider granted at login (the requested ones when
  its answer omits `scope`); later refreshes can narrow them, never widen
  them. Routes that share a session (same issuer and client) but require
  more scopes answer 403; give them their own client if they should log in
  separately.
- Expired access tokens are refreshed with the refresh token
  (`refresh_tokens`), once per session: parallel requests with the same
  cookie wait for one refresh, and each of their answers carries the new
  tokens.
  With cookie storage this works per node; with Redis storage across nodes.
  When the provider rejects the refresh (400 or 401) the session ends; on
  any other failure (unreachable, 5xx, 429) routes with
  `forward_access_token` answer 503 and others continue with the session's
  identity. With `refresh_tokens: false` the session
  lasts until its idle or absolute timeout, and its access token is
  forwarded until it expires, then no longer; it still follows what a
  refresh on another route of the same session produced.
- The routes that start a login, the route of `redirect_uri` and the route
  of `logout_path` must use the same issuer, client and verification
  settings (`discovery_url`, `jwks_uri`, `ssl_verify`, proxies,
  `allowed_algs`, `leeway`, `pkce`) and `session_cookie_name`: they share
  one cookie. Otherwise the callback does not find the pending login (401)
  and a logout ends nothing. They must also use the same `session_storage`
  and a `session_secret` (or `session_secret_fallbacks` entry) that opens
  the others' cookies, and with Redis storage reach the same Redis data:
  the same server and `redis.database` (credentials, TLS settings and
  timeouts can differ as long as they reach those keys). A logout route
  that reads the session elsewhere clears the browser's cookies but either
  records the logout in the other database or records nothing, so copies of
  the cookie stay valid on the routes that logged in. The logout then logs
  `the session cookie did not open` (also seen when a session already
  ended, at most once a minute per worker and configuration).
- `extra_auth_params` are sent to the provider and not checked in its
  answer. `acr_values` or `max_age` there ask for an authentication level
  or a recent sign-in but do not require it: the ID token's `acr` and
  `auth_time` are not checked, and a session started on another route with
  the same issuer, client and verification settings is accepted. Give a
  route that needs a stronger sign-in its own client, and require the
  level or age in the provider's policy for that client.
- `forward_access_token: Authorization` sends the access token to the
  upstream as a bearer token; the client's own `Authorization` header is then
  always removed first. `forward_id_token` sends the ID token.
- Logout is a `POST` to `logout_path`; it ends the session and sends the
  browser to the provider's logout endpoint when one is available. The
  generic preset sends `client_id`, `post_logout_redirect_uri` and an
  available `id_token_hint`. Set `logout_client_id_param` and
  `logout_redirect_param` to change the query parameter names, and
  `end_session_endpoint` to override the endpoint from discovery. A `GET`
  to that path is treated as an ordinary request.
- With `revoke_tokens_on_logout: true`, the gateway sends the refresh
  token first, then the access token. Set `revoke_token_types: [refresh_token]`
  to send only the refresh token. The gateway completes the logout when
  revocation returns `unsupported_token_type`. A JWT validated locally can
  remain usable until it expires.
- A logout `POST` from another site is refused with 403 and the session
  stays: the browser's `Sec-Fetch-Site` must be `same-origin` (or `none`),
  and its `Origin` must match the request's public origin: the `Host` header
  (or a trusted `X-Forwarded-Host`), and the scheme too when the gateway
  knows it (TLS on its own listener, or a trusted `X-Forwarded-Proto`). An application on another origin that
  posts to the logout path (a single-page app on a sibling subdomain, for
  example) must be listed in `logout_allowed_origins`, such as
  `https://app.example.com` (lowercase, no path, no default port). Clients
  that send neither header, such as a server-side call, are not affected.
  Each refusal logs a warning with the received headers and the host the
  plugin compared against.
- Behind a load balancer: one that terminates TLS and forwards the `Host`
  header unchanged needs nothing else (only host and port are compared
  then). With the load balancer in `trusted_ips`, its `X-Forwarded-Proto`,
  `X-Forwarded-Host` and `X-Forwarded-Port` define the public origin; each
  must carry a single value, so make sure it replaces rather than appends to
  any value the client sent. If it rewrites `Host` and is not trusted, list
  the public origin in `logout_allowed_origins`.

### Cookie or Redis sessions

Session activity updates the identity cookie when the clock advances by a
second. Redis keeps the grant under the issuing route's rolling timeout
when another route refreshes it. A concurrent request waiting for the
new grant cookie can return the configured outage status if Redis cannot
finish publishing it. When upgrading from the previous development build,
drain older workers before serving new logins. Older workers do not write
grant retirement markers. Existing logins continue using the earlier
30-second retention safeguard until the user signs in again.

With `session_storage: cookie` (default) the session lives in the browser:
nothing to run, and it works in DB-less and hybrid mode. Logout records are kept in the
`kyorux_oidc_state` shared dictionary (16 MB by default, previously 2 MB).
Each login has one logout record, retained until its original absolute
deadline plus five seconds. A record is written by a logout, by a new login
in a browser that still has an earlier login's cookie (including an idled-out
one), and by a refresh the provider rejects. The gateway warns when free slab
space drops below 20%. Adjust the size with
`nginx_http_lua_shared_dict = kyorux_oidc_state 32m` if needed. For an in-place
upgrade that retains the previous default size and existing records, set
`nginx_http_lua_shared_dict = kyorux_oidc_state 2m` before reloading. Plan any
resize with the same care as a restart of a cookie-session node.

New or repeated browser logins are limited to 20 verified logins per minute
per issuer, client and subject on each node. A login above that rate returns
HTTP 429 with `Retry-After: 60`. Set `config.session_login_rate_limit` to a
higher number for shared accounts with legitimate high login rates, or `0`
to restore the previous unlimited behavior. Counters expire after a minute
and live in the regular OIDC cache, where they can be evicted under memory
pressure. Use the same limit on routes that share an issuer and client.
Refreshes of an existing login and logout requests do not consume this quota.

Refresh locks have their own small dictionary, `kyorux_oidc_locks` (1 MB), so with
the default declarations a full state dictionary never stops refreshes; a
custom nginx template that declares `kyorux_oidc_state` but not
`kyorux_oidc_locks` keeps the locks in the state dictionary, where a full
one refuses them. The first upgrade to a gateway with that dictionary
needs care: see [Upgrading to the refresh lock dictionary](#upgrading-to-the-refresh-lock-dictionary). With Redis
storage, set `maxmemory-policy noeviction`: logout records carry a TTL, so
every other policy, `volatile-*` included, can evict them, even on a Redis
used only for sessions. With `redis.ssl` and `redis.ssl_verify`, the
certificate must match `redis.server_name`, or else `redis.host` (an IP
address must be in the certificate's IP addresses; set `redis.server_name`
when the certificate only names a host). Each callback with a pending login's state stores
that state as used until the pending login would have expired (at most 5
minutes), in Redis with Redis storage; anyone can start a login, so limit
the rate of requests to the callback path when Redis holds the logout
records. The limit must apply before `kyorux-oidc` answers the callback, for
example at the load balancer or ingress in front of the gateway: the bundled
`rate-limiting` plugin runs after `kyorux-oidc` (priority 910 against 1050)
and never sees a callback the plugin answers. If the gateway cannot record
the end of an earlier login, a new login can still complete when its session
storage is available. If a logout record cannot be written, the gateway still
ends the local session and clears the session cookies. It returns HTTP 302
to the provider's logout endpoint when available, or HTTP 503 when no
provider logout endpoint is available (HTTP 500 if local cookie-session
cleanup also fails). These responses include
`X-Kyorux-Logout-Status: partial` and a message that other copies of the session
may remain valid. Check the gateway logs and the state dictionary or Redis
capacity. Provider token revocation,
when configured, is still attempted. Logout normally clears the cookie and
records the logout on the node that served it, but **on other
nodes a copy of the cookie stays valid until its idle or absolute
timeout**, and the record lives in shared memory: a reload keeps it (unless
it changes the dictionary's size), a full restart of the gateway loses it. When that matters, use Redis: logout then ends the login on every node and deletes the session on
the server.

```yaml
config:
  session_storage: redis
  redis:
    host: redis.example.com
    port: 6379
    password: "{vault://env/redis-password}"
```

#### Upgrading to the refresh lock dictionary

> **Warning: restart, do not reload, for the first upgrade to a gateway
> with `kyorux_oidc_locks` (#228), if you use cookie sessions and upgrade
> in place.** A `kong reload` starts new workers while the old ones finish
> their requests. The old workers keep refresh locks in `kyorux_oidc_state`
> and the new ones in `kyorux_oidc_locks`, so for those seconds they do not
> see each other's locks: two requests of the same login can refresh it at
> once. A provider that rotates refresh tokens rejects the second one, and
> that user has to log in again.

When it applies:

- **Only once**, on the first upgrade to a build with the dictionary. Later
  reloads (configuration changes, other upgrades) run old and new workers
  with the same dictionaries and are safe. It applies again only if a custom
  nginx template adds or removes `kyorux_oidc_locks` and the gateway is
  reloaded.
- **Only with `session_storage: cookie`.** With Redis storage the locks are in
  Redis and nothing changes.
- **Only for in-place upgrades followed by `kong reload`** (packages on VMs,
  for example). Replacing the container or pod (Docker, Docker Compose,
  Kubernetes, Helm) starts a new gateway with new workers only: nothing to
  do. Admin API and decK changes do not reload nginx.
- **Only for logins that refresh during those seconds, with a provider that
  rotates refresh tokens.** The effect is a new login for those users; it
  admits nothing it should not.

What to do: run `kong restart` (or stop and start the service) for that
upgrade instead of `kong reload`. A restart has its own cost with cookie
sessions: logout records live in the node's shared memory, so a reload keeps
them and a restart loses them, and a copy of a logged-out cookie works again
on that node until its idle or absolute timeout. Choose the restart when
re-logins are the bigger concern, or reload and accept a few re-logins when
logout records matter more. Either way, the risk lasts only for that one
upgrade.

#### Redis failure, restart and failover

The plugin talks to one Redis endpoint (`redis.host` and `redis.port`; no
Sentinel or Cluster settings). Each session request makes a few Redis calls
(the session, its grant and the logout record), each bounded by
`redis.timeout`, so keep that timeout well below the time your clients wait.

- **Redis is unreachable.** A request with a valid session cookie returns
  HTTP 503 by default (`provider_unavailable_status`), and the gateway logs
  `kyorux-oidc: provider unavailable (session): ...` (at most once a minute
  per worker and plugin instance). If the session cannot be read, a logout
  returns the same status; retry it
  once Redis is back (if the logout record was already written before a later
  step failed, the login has ended anyway). An unauthenticated browser
  navigation still gets a 302 to the identity provider, but the login cannot
  finish: the callback needs Redis and answers 503. Sessions resume when Redis
  is reachable again, unless the outage lasted longer than
  `session_idle_timeout`: no request extends a session while Redis is down,
  so its idle time keeps running and the user signs in again.
- **Redis refuses writes but still answers reads** (a read-only replica during
  a failover, `min-replicas-to-write`, a failed snapshot with
  `stop-writes-on-bgsave-error`). Ordinary session requests keep working:
  they only read, and extending the idle time touches the browser cookie
  only. Logins (the callback), refreshes with `forward_access_token`, and the
  periodic save of a session past 3/4 of its rolling timeout return 503 when
  their writes fail. Without `forward_access_token`, the request continues
  without an access token. A logout still clears the browser's session cookies
  and redirects to the provider when its logout endpoint is available,
  reporting partial logout as described above.
- **Redis restarts empty.** A restart without persistence or complete dataset
  loss removes the session records and the logout records. Existing cookies
  get HTTP 401 on requests that cannot redirect, and browser navigations
  redirect to sign-in; new logins work as soon as Redis is back. Redis-backed
  cookies hold no tokens, so losing the logout records together with the
  session records leaves old cookies unusable, logged-out ones included.
- **Redis comes back with part of its data.** A replica promoted with
  asynchronous replication, or a restore from an RDB snapshot or an AOF
  written with `appendfsync everysec`, can miss the latest writes, including
  an acknowledged logout. If a session record survives without its logout
  record, the logged-out cookie works again until the session expires. Treat
  a timed-out write as unconfirmed and retry a failed logout after recovery.
  In one managed Multi-AZ Redis trial, 32.4 seconds elapsed between
  successful writes; the final primary held all 422 acknowledged test writes
  and the pre-existing logout record. That trial used a Redis client directly;
  end-to-end gateway behavior during a managed failover has not been
  verified. [Redis replication](https://redis.io/docs/latest/operate/oss_and_stack/management/replication/)

For production, use a dedicated Redis instance for sessions, or a dedicated
`redis.database` on an instance where `maxmemory-policy noeviction` applies
(the policy covers every database). Size the instance for peak session usage
so writes can continue. Enable TLS with `redis.ssl: true` and
`redis.ssl_verify: true`. Use persistence such as AOF to keep sessions across
a restart; if a logout must survive one, use `appendfsync always`. For
automatic failover, use a replica and point `redis.host` at the provider's
primary endpoint, the name that follows the writer. [Redis persistence](https://redis.io/docs/latest/operate/oss_and_stack/management/persistence/)

Alert on increases in HTTP 503 responses on session routes and on the
`provider unavailable (session)` log line, and correlate them with Redis
connection, timeout and write errors. After Redis returns, a rise in HTTP 401
responses or sign-in redirects for existing sessions can mean data loss, or
only sessions that idled out during a long outage. Monitor Redis memory
against `maxmemory`, evictions, rejected writes, replica lag, and restart or
failover events. During a recovery drill, check that a live session still
works and a logged-out session stays rejected across gateway replicas.
[Redis INFO metrics](https://redis.io/docs/latest/commands/info/)

## 3. Provider presets

### Verified provider integrations

Provider QA evidence reviewed through December 4, 2026. Browser sign-in in this
table uses authorization code with PKCE. JWT validation refers to API access
tokens. Counts reflect separate QA runs for the configurations shown.

| Provider | Verified with the gateway | Conditions and QA limits |
|---|---|---|
| Keycloak | Browser sign-in, JWT validation, RFC 7662 introspection, group ACLs, session refresh and provider logout | 42 passed. Configure the API audience and include the introspecting client in the token audience. |
| Okta | Browser sign-in, JWT validation, RFC 7662 introspection, group ACLs, session refresh and provider logout | 42 passed, 1 skipped. The test used a custom authorization server. The test tenant's plan blocked the client credentials grant, so API checks used tokens from a browser grant. |
| Auth0 | Browser sign-in, JWT validation, role-based ACLs via a custom claim, session refresh and provider logout | 33 passed, 1 skipped. Use RS256 for ID tokens. RFC 7662 introspection was skipped because the provider offers no endpoint. |
| Microsoft Entra ID | Browser sign-in, JWT validation, application roles via the `roles` claim, and gateway and provider logout | 30 passed, 4 skipped. RFC 7662 introspection, revocation and two checks that waited for token expiry were skipped. Direct provider refresh passed with the original API scopes. Gateway session refresh is covered by mock-provider specs. |
| Amazon Cognito | Browser sign-in, JWT validation, group ACLs, session refresh and hosted logout with the `cognito` preset | 35 passed, 1 skipped. Direct refresh-token revocation passed. The tested access tokens used `client_id` as the audience claim. RFC 7662 introspection was skipped because the provider offers no endpoint. |
| PingOne | Browser sign-in with PKCE S256 and Redis session reuse with the `generic` preset | 12 passed in a single-account smoke test, including discovery, JWKS and separate direct authorization code and refresh token exchanges with PingOne. Gateway session refresh, API JWT validation, role ACLs and logout are outside this run's scope. |

Live provider validation is pending for Google. The Google preset
has automated spec coverage for its configuration. Hosted-provider signing
key rotation, shared sessions across gateway replicas behind a load balancer,
and logout behind a TLS-terminating load balancer remain follow-up coverage.
The provider runs did not exercise MFA.

### Gateway integration and protocol checks

The gateway integration suite uses a mock provider for cases such as signing
key rotation, provider outages and browser session refresh. Its Keycloak
specs exercise scoped API access, introspection, browser sign-in, refresh
and logout against a running provider.

Separately, selected OpenID Foundation Config RP 5.3.5 modules passed for
discovery, rejection of an unexpected discovery issuer, and use of the
advertised JWKS during browser sign-in. Gateway assertions passed for two
ID token signing-key rotations while the cached JWKS was still fresh. Both
official rotation modules stayed in `WAITING` for UserInfo, which the
gateway does not call. An additional check confirmed that, with the same
issuer, the gateway used a newly advertised JWKS URL after the discovery
cache expired. These results cover selected checks only. OIDC certification
is outside their scope.

### Preset settings

Set `config.provider` to select defaults for omitted fields. The default,
`generic`, uses the standard OIDC settings. Explicit values take precedence
over presets, including values saved on an existing configuration.
Configure `issuer` to match discovery exactly and supply your own audience,
client settings and authentication methods. To adopt a preset default on an
existing configuration, remove the corresponding field or set it to null
through the Admin API.

| Preset | Audience claim | Groups claim | RFC 7662 introspection |
|---|---|---|---|
| `generic` | `aud` | Unset | Allowed when the issuer supports it |
| `keycloak` | `aud` | `groups` | Yes |
| `okta` | `aud` | `groups` | Yes, with a custom authorization server |
| `auth0` | `aud` | Unset | Rejected |
| `cognito` | `client_id` | `cognito:groups` | Rejected |
| `entra` | `aud` | `groups` | Rejected |
| `google` | `aud` | Unset | Rejected |

Use the `generic` preset when you configure a separate RFC 7662 endpoint for
an issuer without native introspection. `keycloak` and `okta` need a mapper
or custom claim to include `groups` in the token. Set `groups_claim` if
your issuer uses a different claim. Request access tokens for your own API
when configuring the gateway to validate them.

- The `google` preset is intended for browser login. Set the issuer to
  `https://accounts.google.com` and use your OAuth client ID to verify the
  ID token. The provider issues opaque access tokens and has no RFC 7662
  endpoint, so `bearer` and `introspection` cannot validate them. Logout
  clears the gateway session and goes to `post_logout_redirect_uri` if
  configured.

### Shared setup for provider examples

The five provider guides use the same routes. The browser starts a session at
`https://portal.example.com/`, returns through `/callback` and signs out with
a same-origin `POST /logout`. The signed-out page is public. API clients send
an access token to `https://api.example.com/orders`.

Replace the example hosts and upstream with your own. The hosts must resolve
to the gateway proxy, with HTTPS for the browser. Serve a page at `/`, a
signed-out page at `/signed-out` and an API handler at `/orders` on the example
upstream. Use one provider's configuration at a time for these Route names.
For browser-only or API-only deployments, apply only the corresponding OIDC
plugin and the Routes it uses.

Supply the referenced client and session secrets to the gateway's environment
vault. For example, `{vault://env/oidc-session-secret}` resolves
`OIDC_SESSION_SECRET`. Use a random session secret of at least 32 bytes and
the same value on all participating gateway nodes.

#### decK

Save this file as `oidc-routes.yaml` and save the provider's plugin file under
the name given in its guide.

```yaml
_format_version: "3.0"
services:
  - name: oidc-example
    url: http://upstream.example.com:8080
    routes:
      - name: oidc-example-portal
        hosts: [portal.example.com]
        paths: [/]
        strip_path: false
      - name: oidc-example-signed-out
        hosts: [portal.example.com]
        paths: [/signed-out]
        strip_path: false
      - name: oidc-example-api
        hosts: [api.example.com]
        paths: [/orders]
        strip_path: false
```

For a database-backed gateway, set `ADMIN_URL` to its Admin API address and
load an Admin API write token from your secrets manager into `ADMIN_TOKEN`.
Set `OIDC_PROVIDER_FILE` to the provider filename, for example
`oidc-auth0.yaml`. Validate and apply both files together.

```bash
deck gateway validate --kong-addr "$ADMIN_URL" \
  --headers "Kong-Admin-Token:$ADMIN_TOKEN" oidc-routes.yaml "$OIDC_PROVIDER_FILE" &&
  deck gateway apply --kong-addr "$ADMIN_URL" \
    --headers "Kong-Admin-Token:$ADMIN_TOKEN" oidc-routes.yaml "$OIDC_PROVIDER_FILE"
```

For DB-less, combine the files with `deck file merge` and load the merged
declarative file as in the [DB-less example](#db-less-machine-to-machine-scopes-per-route).

#### Admin API with curl

With the same `ADMIN_URL` (without a trailing slash) and `ADMIN_TOKEN`, run
this Bash block first on a database-backed gateway. Then use that same terminal
for the provider's two plugin requests. The helper uses curl 7.82 or later.
Use this method or decK to create the plugins. To update a plugin created
through POST, use `PATCH /plugins/{id}`.

```bash
oidc_admin() {
  curl --fail-with-body --silent --show-error \
    --header "Kong-Admin-Token: ${ADMIN_TOKEN:?Set ADMIN_TOKEN}" --json @- "$@"
}

oidc_admin --request PUT "$ADMIN_URL/services/oidc-example" <<'JSON'
{"name":"oidc-example","url":"http://upstream.example.com:8080"}
JSON

oidc_admin --request PUT "$ADMIN_URL/services/oidc-example/routes/oidc-example-portal" <<'JSON'
{"name":"oidc-example-portal","hosts":["portal.example.com"],"paths":["/"],"strip_path":false}
JSON

oidc_admin --request PUT "$ADMIN_URL/services/oidc-example/routes/oidc-example-signed-out" <<'JSON'
{"name":"oidc-example-signed-out","hosts":["portal.example.com"],"paths":["/signed-out"],"strip_path":false}
JSON

oidc_admin --request PUT "$ADMIN_URL/services/oidc-example/routes/oidc-example-api" <<'JSON'
{"name":"oidc-example-api","hosts":["api.example.com"],"paths":["/orders"],"strip_path":false}
JSON
```

#### KyUI

1. On the selected gateway connection, create the Service and Routes above
   under **Services** and **Routes**, or use the shared curl commands.
2. Open **Plugins > Add plugin**, select `kyorux-oidc`, and set **Applies to**
   to **One route**. Select `oidc-example-portal`, choose the **Identity
   provider** named in the guide, then set **Use** to **Browser sign-in**.
   Enter `issuer`, `client id`, `client auth method`, `client secret`,
   `redirect uri`, `scopes` and `session secret` from the web configuration.
   Enter list values one per line and paste vault references into the secret
   fields. Under **Advanced configuration**, set `logout path` and `post
   logout redirect uri`. Leave `pkce` and `refresh tokens` enabled, their
   gateway defaults. Click **Add plugin**.
3. Add a second `kyorux-oidc` plugin for `oidc-example-api`. Choose the same
   provider and **Protect an API (JWT)**. Fill `issuer`, `audiences` and
   `required scopes` from the API configuration and set any provider-specific
   fields shown in its guide. Click **Add plugin**. Leave the signed-out Route
   without OIDC or ACL and keep these plugins scoped to individual Routes.

KyUI labels schema fields with spaces in place of underscores. Maps and
records, including `extra auth params` and `redis`, take JSON. The connected
gateway supplies the available fields and defaults. If **Identity provider**
is absent, KyUI uses the ordinary schema form with the fields the gateway
exposes. If the gateway schema supports a field but your KyUI version omits
it, use the Admin API. If the gateway schema omits it too, use a gateway
version that supports that field before applying the example. For a preset
override on an existing plugin, clearing the optional field in KyUI restores
the inherited value. The Admin API equivalent is `{"config":{"field":null}}`
in a PATCH, with the actual field name.

#### Verify sign-in and API access

- Open the portal in a fresh browser session. The provider should receive
  `response_type=code` and `code_challenge_method=S256`. After signing in,
  the callback returns you to the portal and a reload reuses the session.
  To check logout, submit a same-origin form that posts to `/logout`, follow
  the redirect to `/signed-out`, then revisit the portal.
- Obtain an API access token with an approved OAuth test client using the
  audience and scope in the provider guide. Put the token in `ACCESS_TOKEN`
  without printing it. With an upstream that returns 200, the first request
  below returns 200 and the second returns 401. A valid access token for the
  same audience without the required scope returns 403.

```bash
curl -sS -o /dev/null -w '%{http_code}\n' \
  -H "Authorization: Bearer ${ACCESS_TOKEN:?Set ACCESS_TOKEN}" https://api.example.com/orders
curl -sS -o /dev/null -w '%{http_code}\n' https://api.example.com/orders
```

#### Optional group or role restriction

The examples configure the claim that supplies group or role names. To
enforce membership, add the `acl` plugin on the same Route with an allow list.
Browser sessions read this claim from the ID token and bearer requests read
it from the access token. Use the exact value emitted by your provider, such
as `orders-reader`. In KyUI, add `acl` with **Applies to > One route** and
enter the value under `allow`. With decK, append the following entry to the
provider file's `plugins` list.

```yaml
  - name: acl
    route: oidc-example-portal
    config:
      allow: [orders-reader]
```

```bash
oidc_admin "$ADMIN_URL/routes/oidc-example-portal/plugins" <<'JSON'
{"name":"acl","config":{"allow":["orders-reader"]}}
JSON
```

Check with an allowed user and a user without that value. The latter gets
403. For an API ACL, use the API Route and issue a token with the claim
intended for that Route.

### PingOne browser sign-in

Register a confidential OIDC web application in PingOne and add the gateway's
exact `redirect_uri`. Enable Authorization Code, Refresh Token and PKCE S256,
and set token endpoint authentication to Client Secret Basic.
[PingOne OIDC application settings](https://docs.pingidentity.com/pingone/applications/p1_edit_application_oidc.html)

In the gateway, use `provider: generic` and the issuer from the PingOne
environment's discovery document, for example
`https://auth.pingone.com/<environment-id>/as`. Set `client_auth_method` to
`client_secret_basic`, use the `session` and `authorization_code` methods,
and request the `openid`, `profile` and `offline_access` scopes. The smoke
test used Redis for session storage. See [browser sign-in](#2-log-users-in-browser)
for the gateway callback and session settings.

### `cognito`

See [Configure Amazon Cognito for kyorux-oidc](https://kyorux.com/docs/guides/oidc-cognito/)
for audience claims, hosted logout and the full configuration.

### `auth0`

See [Configure Auth0 for kyorux-oidc](https://kyorux.com/docs/guides/oidc-auth0/)
for RS256 signing, API audiences and the full configuration.

## 4. Migrating from the archived community OIDC plugin

The archived community OIDC plugin is not compatible with the 3.9 libraries
the gateway ships. Its settings map to `kyorux-oidc` like this:

| Community setting | `kyorux-oidc` |
|---|---|
| `discovery` | `issuer` (or `discovery_url`) |
| `bearer_only: "yes"` | `auth_methods: [bearer]` or `[introspection]` |
| `bearer_jwt_auth_enable`, `bearer_jwt_auth_allowed_auds` | `auth_methods` contains `bearer`, `audiences` |
| `ssl_verify: "no"` (its default) | `ssl_verify: true` (default) |
| `filters`, `ignore_auth_filters` | A separate route without the plugin for public paths |
| `validate_scope`, `scope` | `required_scopes` |
| `header_names` + `header_claims` | `upstream_headers` |
| `X-Userinfo`, `X-Access-Token`, `X-ID-Token` (sent by default) | Nothing by default; `upstream_headers`, `forward_access_token`, `forward_id_token` |
| `redirect_uri` derived from the request path | `redirect_uri`, an absolute URL registered at the provider |
| `logout_path: /logout` (default, GET) | `logout_path` unset by default; POST only |
| `session_secret` | `session_secret`, at least 32 bytes |

## 5. Troubleshooting

- **401 and `error="invalid_token"`**: the reason is logged at `info` level
  with a short hash of the token (never the token itself), for example
  `token 3fa2c1d0be91 rejected (bearer): audience mismatch`.
- **503**: the provider (discovery, JWKS, introspection or the token
  endpoint) cannot be reached from the gateway and nothing is cached, or the
  Redis session store fails. The cause is logged at `error` level at most
  once a minute.
- **TLS handshake with provider failed**: the provider's certificate chain
  could not be verified; the error log names the provider host and port and
  includes the TLS error, at most once a minute per provider and TLS
  settings (on every failure while the `kyorux_oidc` shared dictionary is
  full). Check that the provider serves its intermediate
  certificates, that `lua_ssl_trusted_certificate` trusts the issuing CA
  chain and that `lua_ssl_verify_depth` (default 3) is sufficient. Other
  handshake failures (timeout, connection closed, protocol mismatch, a
  certificate for another host name) are logged as ordinary provider errors
  (`TLS handshake failed: <error>`).
- **500 on every session request**: `session_secret` is shorter than 32
  bytes after its vault reference was resolved, usually because the
  reference did not resolve.
- **`issuer in discovery does not match config.issuer`**: copy `issuer` from
  the provider's `/.well-known/openid-configuration` exactly, including any
  trailing slash.
- **Private CA**: add it to `lua_ssl_trusted_certificate`. `ssl_verify: false`
  is only for local development; it logs a warning.
- **`recv() failed (104: Connection reset by peer)` at `error` level,
  followed by `kyorux-oidc: pooled connection to the provider was closed by
  the peer (...); retried on a new connection` at `notice` level**: expected
  and harmless. The provider, or a proxy or load balancer in front of it,
  closed an idle connection just as the plugin reused it. nginx logs the
  failed read itself, then the plugin sends the call again on a new
  connection (discovery, JWKS and introspection only) and logs the notice
  once that call has succeeded. Only an error without the notice means the
  call failed. If the notice is frequent, the provider side closes idle
  connections sooner than the plugin's 60 second keepalive.
- **Login loops**: check that every node has the same `session_secret`, that
  the cookie reaches the gateway (`session_cookie_secure: true` needs HTTPS),
  and that the provider's redirect URI matches `redirect_uri` exactly.
