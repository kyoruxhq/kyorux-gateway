# Spec: OpenID Connect plugin (`kyorux-oidc`)

| | |
|---|---|
| Issue | #182 (part 1), absorbs #71, enables #105 |
| Status | **Agreed by the owners** (decisions in §15), pending review in the PR |
| Scope | Resource-server validation (JWT bearer tokens against a JWKS, token introspection), scope checks, consumer mapping, and browser login (authorization code + PKCE) with sessions |
| Out of scope | Acting as an identity provider, token issuing or signing for upstreams, SAML, LDAP, compatibility with the upstream Enterprise plugin's configuration |

## 1. Problem

The 3.9.4 open-source baseline has no OpenID Connect support. Its `jwt` plugin only verifies tokens
with static keys uploaded per consumer, so it cannot follow an identity
provider's JWKS, and key rotation in Keycloak, Cognito, Okta, Auth0 or Entra ID
breaks it (#71). There is no browser login flow at all. Upstream points users to its
Enterprise OpenID Connect plugin.

The most-starred community OIDC plugin for the gateway and its main fork are archived.
An evaluation for #182 found that neither can be adopted as is:

- The original targets the 0.x/1.x plugin APIs, which 3.x removed.
- The fork pins a `lua-resty-openidc` release that requires
  `lua-resty-session` 3.x, while the 3.9.4 baseline ships 4.1.5 for its `session`
  plugin. Both cannot be installed at the same time.
- Its defaults and code have security problems: TLS verification of the
  identity provider is off by default, unanchored path patterns can skip
  authentication, identity headers sent by the client reach the upstream, and
  an invalid bearer token falls through to a browser login instead of a 401.
- Its tests do not run against any 3.x release.

Kyorux therefore writes its own plugin. Bearer tokens are verified with
libraries the gateway already ships. The browser login flow was first built
on the protocol library underneath, `lua-resty-openidc` (Apache-2.0), and
then reimplemented on `lua-resty-session` during review (D8, §15): the
library could not be configured to coordinate token refresh, bound response
sizes, keep provider errors out of the logs or leave worker-wide state alone.

## 2. Goals

1. Validate JWT access tokens from any OIDC or OAuth 2.0 provider against its
   JWKS, with key rotation, and no per-consumer key upload (#71).
2. Validate opaque tokens through RFC 7662 introspection.
3. Enforce required scopes per route or service (#105).
4. Map the token to a consumer when wanted, so `acl`, `rate-limiting` and
   logging plugins work as with other authentication plugins.
5. Log users in through the authorization code flow with PKCE, keep a session,
   refresh tokens and log out (RP-initiated logout).
6. Secure by default: TLS verification on, no `none` or HMAC algorithms, issuer
   and audience always checked, tokens never forwarded or logged unless
   configured.
7. Same behavior in traditional, DB-less and hybrid mode, with decK and KIC.

## 3. Non-goals

- Compatibility with the configuration of the upstream Enterprise OpenID Connect
  plugin. Kyorux does not reuse its code or field names.
- Accepting the archived community plugin's configuration unchanged. The
  migration guide maps its fields (§12).
- Path filters inside the plugin. Routes already select which requests a
  plugin runs on (§9.4).
- Phase 3 features (§13): `private_key_jwt`, DPoP, mTLS-bound tokens, PAR,
  `form_post`, back-channel logout, token exchange.

## 4. Concept

One plugin, `kyorux-oidc`, attached to a route, service or globally. Each
instance enables one or more **authentication methods**:

| Method | Request carries | Plugin does | Phase |
|---|---|---|---|
| `bearer` | `Authorization: Bearer <JWT>` | Verifies signature against the cached JWKS, then claims | 1 |
| `introspection` | `Authorization: Bearer <token>` | POSTs the token to the introspection endpoint, caches the answer | 1 |
| `session` | Session cookie | Opens the session, refreshes tokens if needed | 2 |
| `authorization_code` | Nothing (browser) | Redirects to the provider, handles the callback, creates the session | 2 |

Evaluation order for a request, `access` phase:

```
Authorization: Bearer present?
  yes -> JWT-shaped and `bearer` enabled?       -> bearer validation
         otherwise `introspection` enabled?      -> introspection
         neither                                 -> 401
         (an invalid token is always 401; it never falls through to login)
  no  -> `session` enabled and cookie valid?     -> authenticated
         `authorization_code` enabled and
         method is GET or HEAD?                  -> 302 to the provider
         otherwise                               -> 401 (or anonymous, §8)
```

Phase 1 needs **no new Lua dependency**: discovery and JWKS are fetched with
`lua-resty-http`, JWKs are loaded with `lua-resty-openssl` (`format = "JWK"`),
and signatures are verified with `lua-resty-openssl` on cached key objects
(the same calls the bundled `jwt` plugin's parser makes, without its asserts), all already
shipped with the 3.9.4 baseline. Phase 2 uses `lua-resty-session`, which the
baseline also ships (§11).

## 5. Configuration

Booleans are booleans, not `"yes"`/`"no"` strings. Secret fields are
`referenceable = true` (vault references) and `encrypted = true`, so read-only
Admin API tokens see `<redacted>` (#62).

### 5.1 Provider

| Field | Type | Default | Description |
|---|---|---|---|
| `provider` | `generic`, `keycloak`, `okta`, `auth0`, `cognito`, `entra`, `google` | `generic` | Fills omitted settings. Explicit values take precedence. |
| `issuer` | string (URL) | required | Expected `iss`, compared exactly. Discovery is `<issuer>/.well-known/openid-configuration` unless `discovery_url` is set. The `issuer` in the discovery document must equal this value. |
| `discovery_url` | string (URL) | *(empty)* | Override for providers that publish discovery elsewhere. |
| `jwks_uri` | string (URL) | *(from discovery)* | Override, or the only provider setting for issuers without discovery (plain OAuth 2.0). |
| `introspection_endpoint` | string (URL) | *(from discovery)* | Override. |
| `end_session_endpoint` | string (URL) | discovery or preset fallback | Override the provider's browser logout endpoint. |
| `revocation_endpoint` | string (URL) | *(from discovery)* | Override. |
| `client_id` | string | *(empty)* | Required for `introspection` and phase 2 methods. |
| `client_secret` | string, secret | *(empty)* | Required unless `client_auth_method = none`. |
| `client_auth_method` | `client_secret_basic`, `client_secret_post`, `none` | `client_secret_basic` | Token and introspection endpoint authentication. `none` is for public clients and requires `pkce = true`. |
| `ssl_verify` | boolean | `true` | Verify the provider's TLS certificate against `lua_ssl_trusted_certificate`. Turning it off logs a warning at every config load. |
| `timeout` | integer, ms | `5000` | Per call to the provider. |
| `http_proxy`, `https_proxy` | string (URL) | *(empty)* | Proxy for calls to the provider, for `http` and `https` destinations. An `http://` URL without user info, query or fragment: the bundled HTTP client reaches the proxy over plain HTTP (an `https` destination goes through `CONNECT`), and keeps the whole proxy URL in a connection-pool name it logs at debug level. A loopback provider URL is never sent through the proxy when the issuer is on loopback too (a provider on this host); with a remote issuer, a loopback URL from its discovery document goes through the proxy like any other (#225). |
| `provider_unavailable_status` | integer, `500`-`599` | `503` | Status returned when the provider cannot be reached and nothing usable is cached (§7.3). |

All provider URLs must be `https`, except for `localhost`, `127.0.0.0/8`
and `[::1]` when `ssl_verify = false` (tests and local development). The schema checks
configured URLs, discovery checks advertised ones, and every URL is checked
again with the same rules right before a call, so a stored configuration
that predates a rule is covered too (#225). The schema keeps the rules on
`client_secret` and `session_secret` in checks of their own: Kong skips an
entity check when one of its fields holds a vault reference, so a referenced
secret skips only its own presence and length check, never the other rules
(at runtime a resolved session secret under 32 bytes is refused; a missing
client secret makes the provider refuse the client). The plugin also runs
the schema's main rules on each configuration object it runs, once: a
configuration that breaks one, stored while a vault reference turned the
rules off or before a rule existed, refuses every request (the callback and
logout paths too) with 500 and logs the rule at error level. That check
leaves out what can change under the same configuration object or is not
passed to the plugin: the secrets and the fallback secrets (Kong resolves
vault references in place before each request; their resolved lengths are
checked where they are used: a short session secret is refused, a short
fallback is logged and ignored) and the plugin's `protocols` (a session
configuration limited to gRPC is not refused at runtime). In DB-less
mode the whole declarative configuration is validated with the schema
whenever one is loaded, so a declarative file or `POST /config` with such a
configuration is refused: `kong start` with that file fails, the
`POST /config` answers 400, and after `kong reload` the new configuration
does not take effect (the command can still report success). A node that
starts from the configuration it already holds, without loading a file,
keeps running it, and the runtime check applies. In hybrid mode
with full configuration sync (the default), a data plane rejects a new
configuration that contains such an enabled plugin and keeps its previous
one; with `cluster_incremental_sync`, entities are applied as they arrive
and the runtime check refuses requests through that plugin. A configured
`end_session_endpoint` that fails the URL rules is refused with the rest of
the configuration; the logout code also never redirects to one (it skips
the provider and logs a warning once per configuration). They must not
carry user info, a fragment, whitespace or control characters, whether
configured or advertised in discovery. The
host is read the way the HTTP client reads it, the authority ending at the
first `/`, `?` or `#`, so the rules apply to the host that is connected to,
and it must be a plain `host[:port]`: letters, digits, `.`, `-` and `_`, or
an IPv6 literal in brackets (with no `]` later in the URL), and a port from
1 to 65535 (#222).

Preset defaults are applied when a field is used. Admin API responses and
declarative exports can show an unset field.

| Preset | Audience claim | Groups claim | Logout redirect parameter | Send ID token hint | Token types to revoke | RFC 7662 introspection |
|---|---|---|---|---|---|---|
| `generic` | `aud` | unset | `post_logout_redirect_uri` | yes | refresh and access | allowed |
| `keycloak` | `aud` | `groups` | `post_logout_redirect_uri` | yes | refresh and access | allowed |
| `okta` | `aud` | `groups` | `post_logout_redirect_uri` | yes | refresh and access | allowed |
| `auth0` | `aud` | unset | `post_logout_redirect_uri` | yes | refresh | rejected |
| `cognito` | `client_id` | `cognito:groups` | `logout_uri` | no | refresh | rejected |
| `entra` | `aud` | `groups` | `post_logout_redirect_uri` | yes | refresh and access | rejected |
| `google` | `aud` | unset | `post_logout_redirect_uri` | yes | refresh and access | rejected |

All presets default the logout client parameter to `client_id`. They
leave authentication methods and revocation enablement under the user's
control. The schema rejects `introspection` for presets that lack RFC
7662, even if an endpoint is supplied. Use `generic` for a deployment with a
separate compatible introspection endpoint. With `cognito`, a session
`logout_path` requires `post_logout_redirect_uri`, which must be registered
as an app client sign-out URL.

With the `cognito` preset,
[`/logout`](https://docs.aws.amazon.com/cognito/latest/developerguide/logout-endpoint.html)
takes `client_id` and `logout_uri` (an allowed sign-out URL) and no
`id_token_hint`.
[`/oauth2/revoke`](https://docs.aws.amazon.com/cognito/latest/developerguide/revocation-endpoint.html)
accepts only refresh tokens (anything else gets `400 unsupported_token_type`),
and revoking one also revokes the access tokens issued with it. User pools
have no RFC 7662 endpoint. Both endpoints are on the user pool domain. When
discovery has no logout URL, the gateway uses `/logout` on the domain of the
discovered `/oauth2/authorize`; when it cannot (discovery fetched, but no
usable URL), a logout of a session logs which setting to add
(`end_session_endpoint`, or `revocation_endpoint` when revocation is on). A real user pool passed the private provider suite with the preset.

### 5.2 Methods and bearer validation

| Field | Type | Default | Description |
|---|---|---|---|
| `auth_methods` | array of `bearer`, `introspection`, `session`, `authorization_code` | `["bearer"]` | §4. `authorization_code` requires `session`. |
| `audiences` | array of strings | required with `bearer` or `introspection` | At least one must appear in `audience_claim` (string or array). Checked on every token: a configuration without audiences accepts no bearer or introspected token (#225). |
| `audience_claim` | string | preset, usually `aud` | Claim compared with `audiences`. Use the default `client_id` with `cognito` access tokens without `aud`. Set `aud` explicitly for resource-bound tokens. |
| `allowed_algs` | array, subset of `RS256/384/512`, `PS256/384/512`, `ES256/384/512`, `EdDSA` | `["RS256", "PS256", "ES256"]` | HMAC algorithms and `none` are not accepted values. The JWK's `kty` (and `crv`) must match the token's `alg`. |
| `token_types` | array of strings | *(empty: no check)* | Accepted `typ` header values, for example `["at+jwt"]` (RFC 9068). |
| `leeway` | integer, seconds, 0-300 | `30` | Clock skew for `exp`, `nbf`, `iat`. Per instance, never global. |
| `required_claims` | array of strings | `["exp"]` | Claims that must be present. `iss`, `aud` and `exp` are always checked when present; `exp` is required by default (#15). |
| `max_token_size` | integer, bytes | `8192` | Larger `Authorization` values are rejected before parsing. |
| `jwks_cache_ttl` | integer, seconds | `3600` | How long a fetched JWKS is used before a background refresh. |
| `jwks_refresh_min_interval` | integer, seconds | `30` | §7.2: minimum time between forced refreshes for an unknown `kid`. |
| `jwt_cache_ttl` | integer, seconds | `60` | §6.1: upper bound for remembering a verified JWT per worker; never beyond the token's `exp`, and only until the next stored JWKS refresh. `0` disables the cache. |
| `introspection_cache_ttl` | integer, seconds | `60` | Upper bound for caching an active result; never beyond the token's `exp`. `0` disables the cache. |
| `introspection_negative_ttl` | integer, seconds | `5` | Cache for inactive results. |
| `introspect_jwts` | boolean | `false` | Introspect JWT-shaped tokens too (to see revocation), instead of verifying them locally. Requires `introspection`. |

### 5.3 Scopes (#105)

| Field | Type | Default | Description |
|---|---|---|---|
| `required_scopes` | array of strings | *(empty)* | Scopes the token must carry. |
| `scopes_match` | `all`, `any` | `all` | Whether every listed scope or at least one is needed. |
| `scope_claims` | array of strings | `["scope", "scp"]` | Where to read scopes: the first claim present wins; a string split on spaces (RFC 6749 §3.3; a tab or line break stays part of a scope) or an array. |

### 5.4 Identity and upstream

| Field | Type | Default | Description |
|---|---|---|---|
| `consumer_claim` | array of strings | *(empty: no consumer)* | Claims to find a consumer: the first one present (not absent or `null`) is looked up (§8), for example `["azp", "client_id"]` for machine clients or `["sub"]`. |
| `consumer_by` | array of `username`, `custom_id`, `id` | `["username", "custom_id"]` | Consumer fields matched against the claim value. |
| `consumer_required` | boolean | `true` | With `consumer_claim` set and no match: `true` rejects (§8), `false` continues without a consumer. |
| `anonymous` | string (consumer `id` or `username`) | *(empty)* | Same meaning as in the other authentication plugins. |
| `groups_claim` | string | preset, otherwise unset | Claim copied into `authenticated_groups`, usable by `acl`. |
| `upstream_headers` | array of `{ header, claim }` | *(empty)* | Claims sent to the upstream. Strings as is, arrays joined with `, `, objects as JSON. Never `Cookie`, `Authorization`, a consumer identity header or a header the proxy sets itself (`X-Forwarded-For`, `X-Forwarded-Proto`, `X-Forwarded-Host`, `X-Forwarded-Port`, `X-Forwarded-Path`, `X-Forwarded-Prefix`, `X-Real-IP`, `Via`, `Connection`, `Upgrade`, `TE`, `Keep-Alive`, `Expect`, `Content-Length`, `Transfer-Encoding`, `X-Kong-Request-Id`, `Host`, `Proxy`, `Proxy-Connection`; other `X-Forwarded-*` names are not set by the proxy and are allowed). |
| `forward_access_token` | string (header name) | *(empty)* | Session methods: send the access token to the upstream in this header (`Authorization` gets the `Bearer ` prefix, and the plugin then owns that header upstream: the client's value is always removed). |
| `forward_id_token` | string (header name) | *(empty)* | Session methods: send the raw ID token in this header. |

`Cookie` is never a destination, `Authorization` only for
`forward_access_token`, the identity headers of authentication plugins
(`X-Consumer-ID`, `X-Consumer-Custom-ID`, `X-Consumer-Username`,
`X-Credential-Identifier`, `X-Anonymous-Consumer`, `X-Consumer-Groups`,
`X-Authenticated-Groups`) never, and no two destinations may name the same
header (all compared case-insensitively).
| `hide_credentials` | boolean | `true` | Remove the client's `Authorization` header and the session cookie before proxying. Matches Kyorux's hardened default for other authentication plugins. |

### 5.5 Browser login and session (phase 2)

| Field | Type | Default | Description |
|---|---|---|---|
| `redirect_uri` | string (absolute URL) | required with `authorization_code` | Registered at the provider. Requests to its path are the callback; that path is reserved and never proxied. Its path must be plain (no percent escapes, `;` parameters, `//` or dot segments), so it reads the same as nginx's normalized request path. |
| `scopes` | array of strings | `["openid"]` | Requested at login. Must include `openid`. |
| `pkce` | boolean | `true` | S256 PKCE. `false` only for providers that reject it; then a warning is logged at config load. |
| `extra_auth_params` | map | *(empty)* | Extra authorization request parameters (`prompt`, `login_hint`). `state`, `nonce`, `code_challenge*`, `redirect_uri`, `client_id`, `response_type` and `scope` cannot be overridden. They are not part of the session policy and the answer is not checked against them: `acr_values` or `max_age` here are requests to the provider, not requirements (no `acr` or `auth_time` check; a session from another route of the same policy is accepted). |
| `session_secret` | string, secret | required with `session` | At least 32 bytes. Same value on every node. A vault reference that resolves to fewer than 32 bytes (an unresolved reference resolves to an empty string) makes session requests fail with 500: a key derived from it would be public. |
| `session_secret_fallbacks` | array of strings, secret | *(empty)* | Old secrets still accepted for reading, for rotation. Each at least 32 bytes; values that resolve shorter are ignored. |
| `session_storage` | `cookie`, `redis` | `cookie` | `cookie` is stateless and works in every mode. `redis` uses the same Redis record as `rate-limiting` (`kong.tools.redis.schema`). |
| `session_cookie_name` | string | `kyorux` | Prefix of the cookie names. Each session (issuer, client and admission policy: `discovery_url`, `jwks_uri`, `ssl_verify`, proxies, `allowed_algs`, `leeway`, `pkce`) uses `<name>_oidc_<8 hex>`, derived from them, and `<name>_oidc_<8 hex>_g` for its tokens (§6.4), plus `<name>_oidc_<8 hex>_login` while a login is pending (bound to the same policy) and, with Redis storage, `<name>_oidc_<8 hex>_lid` naming the login (§6.5), so sessions of different instances never share a cookie (lua-resty-session keeps one creation time and one write per cookie). Routes with the same issuer, client and verification policy share the session; a route with a weaker policy never accepts a stricter route's session, and changing the policy ends existing sessions. |
| `session_cookie_secure` | boolean | `true` | |
| `session_cookie_samesite` | `Lax`, `Strict`, `None` | `Lax` | `Strict` breaks the return from the provider in most browsers; the schema allows it with a warning. |
| `session_idle_timeout` | integer, seconds | `900` | |
| `session_absolute_timeout` | integer, seconds | `86400` | |
| `session_login_rate_limit` | integer, logins per minute | `20` | Per issuer, client and subject on each node, after ID token verification. `0` disables the limit. |
| `refresh_tokens` | boolean | `true` | Use the refresh token when the access token in the session has expired. With `false`, the session still lasts until its idle or absolute timeout, but an expired access token is no longer forwarded (`forward_access_token`). |
| `logout_path` | string | *(empty: no logout endpoint)* | Path that ends the session. Only `POST` is accepted (a `GET` cannot log a user out from a third-party page). A plain path, like the one of `redirect_uri`. |
| `post_logout_redirect_uri` | string (URL) | *(empty)* | Destination after sign-out, fixed in config. |
| `logout_redirect_param` | string | preset, usually `post_logout_redirect_uri` | Query parameter for `post_logout_redirect_uri`. |
| `logout_client_id_param` | string | `client_id` | Query parameter for `client_id`. This name and `logout_redirect_param` must be distinct and cannot be `id_token_hint`. |
| `logout_id_token_hint` | boolean | preset, usually `true` | Add the stored ID token as `id_token_hint` when available. |
| `revoke_tokens_on_logout` | boolean | `false` | Call the revocation endpoint (RFC 7009) on logout. |
| `revoke_token_types` | array of `refresh_token`, `access_token` | preset, usually both | Token types to revoke, with refresh first. The gateway logs `400 unsupported_token_type` at info level and completes logout. |
| `logout_allowed_origins` | array of strings | `[]` | Other origins allowed to `POST` to `logout_path` (§6.5), exactly as browsers send them: `scheme://host[:port]`, lowercase, no path, no default port, no trailing dot, a port in 1-65535, IPv6 literals in brackets (`https://[::1]:8443`). The gateway's own origin is always allowed. |
| `unauth_redirect_methods` | array of HTTP methods | `["GET", "HEAD"]` | Methods that may be redirected to login; others get 401. |

Entity checks: `bearer` or `introspection` require `audiences`;
`authorization_code` requires `session`, `redirect_uri`, `client_id` and
`session_secret`; `logout_path` and the callback path cannot be equal;
`session` needs `http` or `https` among the route protocols.

## 6. Flows

### 6.1 Bearer JWT (phase 1)

1. Read `Authorization: Bearer <token>` only. Query string and form body are
   never read (#16). Reject if larger than `max_token_size`. A `Bearer`
   header whose value does not parse is a 401 (`invalid_request`), never
   passed on as another scheme.
2. Parse strictly: exactly three base64url segments, canonical encoding (no
   padding, no standard alphabet, no non-zero trailing bits), JSON objects for
   header and claims, and no `crit` header.
3. Check `alg` is in `allowed_algs` before touching keys. Check `typ` if
   `token_types` is set.
4. Select the JWK by `kid` (§7.2). A token without `kid` is accepted only when
   the JWKS has exactly one key matching the algorithm.
5. Verify the signature with the PEM built from the JWK. The key must have
   `use = sig` or no `use`, `key_ops` that include `verify` or no
   `key_ops` (RFC 7517 §4.3), and its `alg`, if present, must equal the
   token's.
6. Verify claims: `iss` equals `issuer`; `aud` (or `audience_claim`) intersects `audiences`; `exp`,
   `nbf`, `iat` with `leeway`; `required_claims` present.
7. Check scopes (§5.3): failure is 403 with `error="insufficient_scope"`.
8. Map identity (§8) and set upstream headers (§9).

A worker can skip steps 2, 3 and 5, and the key selection in step 4, for a
token that previously passed steps 2 to 6 (#206). The worker's LRU stores up
to 10,000 entries across all plugin configurations, keyed by `sha256(JWT)`
within a scope tied to the configuration table; the token itself is not
kept. Updating the plugin
configuration creates a new scope. An entry lives for at most
`min(jwt_cache_ttl, exp - now)` seconds. Failed verifications, tokens
without `exp`, tokens inside expiry leeway and documents that could not be
stored in the shared JWKS cache are ineligible. Each entry stores at most
4 KiB of decoded claims JSON (about 39 MiB of payload per worker at
capacity, plus cache overhead); tokens with larger claims are verified on
every request.

A hit uses the same discovery and JWKS refresh path as step 4 and must
match the generation used to verify the signature. A stored JWKS fetch
whose body differs from the stored one (SHA-256 of the response) advances
the shared generation, invalidating earlier verifications on every worker
of the node; a byte-identical body keeps it (#228), so a different
serialization of the same keys still advances it. The worker checks the
entry's deadline again after resolving the JWKS, which can yield. A hit
decodes a fresh claims table for step 6 and runs steps 7 and 8 as usual.

### 6.2 Introspection (phase 1)

1. Same token extraction as 6.1.
2. Cache lookup by `sha256(token)` within the plugin instance's namespace.
3. `POST` to the introspection endpoint with `token` and
   `token_type_hint=access_token`, client authenticated per
   `client_auth_method`.
4. The response must be JSON with a boolean `active`. Only `true` is
   accepted; a truthy non-boolean is an invalid response. The audience
   (`aud`, or `audience_claim`) is required and checked as in 6.1, so a token
   for another API of the same provider never passes; `iss`, if present,
   must equal `issuer`; `required_claims` (`exp` by default) must be present.
5. Cache active results for `min(introspection_cache_ttl, exp - now)` and
   inactive ones for `introspection_negative_ttl`. Concurrent misses for the
   same token on one node share one request, under an owner-checked lock
   kept in the `kyorux_oidc` cache (§7.1). The call ends before the lock
   does, and its answer is cached only while the lock is still its own and
   the entry is unchanged since the call started, so among calls under the
   lock, a late "active" answer never replaces the verdict of a later call;
   a call that could not take the lock serves only its own request. With
   both TTLs at 0, an inactive answer replaces an entry it finds cached
   (stored under earlier TTLs), with the TTL that entry had left, and skips
   an empty slot (#228). Writers without the lock (inactive answers with
   `introspection_cache_ttl: 0`, and this replacement) use separate
   dictionary calls for their check and write, so while workers with
   different TTLs for the same plugin run side by side, during a
   configuration change, a late "active" answer can still be cached over
   them; a reader with a positive `introspection_cache_ttl` may then serve
   it within that TTL, and one with both TTLs at 0 never does. With
   `introspection_cache_ttl: 0` an active answer is never cached, so no
   lock is taken and each request asks the provider (#204); an inactive
   answer is still cached if the token's cache entry holds the same value
   as before the call (an entry stored and expired again within the call
   is not seen; only inactive answers are stored on this path). The
   requests for an inactive token that miss the cache, the first ones and
   again each time the cached answer expires, each ask the provider during
   one provider call.
6. Scopes and identity as in 6.1.

### 6.3 Authorization code with PKCE (phase 2)

Implemented in the plugin (`login.lua`) on `lua-resty-session`. Every call to
the provider goes through the same client as bearer validation (TLS
settings, proxy, 512 KB cap), and ID tokens are verified with the same code
and JWKS cache as bearer tokens.

The callback path and `POST <logout_path>` are **reserved**: the plugin
answers them before anything else, whatever credential the request carries
(a bearer token, another plugin's credential with `anonymous`, a skipped
preflight). They are never proxied, and their failures never fall back to
the anonymous consumer.

1. Unauthenticated `GET` or `HEAD` (no bearer token, no valid session; not
   gRPC): store `state` and `nonce` (32 random bytes each), the PKCE
   `code_verifier`, the requested scopes and the original URL in a
   pending-login cookie (`<session cookie>_login`, encrypted like the
   session, always in the browser even with Redis storage, at most 3
   pending logins so tabs opened one after another work (two tabs that
   start a login at the same instant, before either answer reached the
   browser, each write the cookie from the same earlier state, so the
   later answer drops the other tab's pending login, whose callback then
   gets 401); it is rewritten
   from scratch each time, so it lives 5 minutes from the latest login, and
   cleared once empty or expired), then 302 to the provider's
   `authorization_endpoint` with `code_challenge_method=S256`. Original URLs
   over 512 bytes are replaced with `/`, which keeps the cookie small. Only
   navigations start a login: a request with `Sec-Fetch-Mode` other than
   `navigate` (fetch, XHR) gets 401, so background requests do not push out
   the login of the tab where the user signs in. `extra_auth_params` cannot override the
   reserved parameters.
2. Callback on the path of `redirect_uri` (`GET` only):
   - `code`, `state`, `error` and `iss` must each appear at most once (400
     otherwise).
   - `state` must match a pending entry created less than 5 minutes ago. It
     is single use: its hash is recorded until the pending entry would expire
     (per node with cookie storage, in Redis with Redis storage), so a copy
     of the pending-login cookie cannot replay it. The age is checked again
     after recording it, so a callback that resumes after the entry expired
     (discovery and the store can yield) is refused as expired. Only that entry is removed; other tabs keep
     theirs.
   - `error` from the provider gives a generic 401; only the error code is
     logged.
   - `iss`, when present, must equal `issuer` (RFC 9207); it is required
     when discovery announces `authorization_response_iss_parameter_supported`.
   - The code is exchanged at the `token_endpoint` with the
     `code_verifier`, the client authenticated per `client_auth_method` (a
     public client sends `client_id` in the body). Only a 400 or 401 with an
     OAuth `error` is a rejection (401); any other answer (unreachable, 5xx,
     429, redirects) gives `provider_unavailable_status`.
   - The response must carry a bearer `access_token` and an `id_token`;
     `refresh_token`, `scope` and `expires_in` (a number, or a numeric
     string) must have the right types.
   - The ID token is validated: signature with an algorithm in
     `allowed_algs` and a key from the JWKS (§6.1, §9.5), `iss`, `aud`
     contains `client_id` and every other audience is in `audiences`, `azp`
     equals `client_id` when present and is required with several
     audiences, `sub`, `exp`, `iat`, `nbf`, and `nonce` equals the stored
     nonce.
   - The granted scopes are the response's `scope`, or the requested ones
     when it is omitted (RFC 6749 §5.1).
   - With `pkce` on, a pending login without a verifier is refused.
   - A callback that fails before the token request (expired, `error`, no
     `code`, no verifier, discovery unavailable, an `iss` check of RFC 9207,
     no `token_endpoint`) records nothing and leaves the pending-login
     cookie as it is, so it can be retried; the used state is recorded right
     before the token request, and a callback whose pending login expired
     by then is refused even if the record was written.
   - A new session is created (new ID, no fixation, and a full absolute
     timeout; an older login of the browser, also one this route's own
     timeouts no longer accept, is ended like a logout and its session
     destroyed first; if recording the previous login's end fails, the
     gateway logs the failure and continues), then 302 to the original URL.
     Verified logins above `session_login_rate_limit` return 429 before
     replacing the previous session. The login gets
     an absolute deadline (login time plus `session_absolute_timeout` of the
     route that created it) that every route enforces. A replayed callback never rewrites the
     pending-login cookie. A cookie that cannot be written gives 500;
     a Redis store that fails gives 503.
3. **Open redirect protection**: the original URL is the request's own path
   and query, captured by the plugin. Before redirecting, it must start with a
   single `/`, and must not start with `//` or `/\`, nor contain control
   characters after percent-decoding. Anything else becomes `/`.

### 6.4 Session and refresh (phase 2)

- A login is two cookies of `lua-resty-session` under the same audience
  policy: the session (`<name>_oidc_<8 hex>`: login id, nonce, login time
  and deadline; idle activity extends it, and its idle and absolute
  timeouts apply) and its grant (`<name>_oidc_<8 hex>_g`: ID token, access
  and refresh tokens, their times and the granted scopes; written only at
  login and with a refresh's result, by the request that refreshed and by
  those that found its shared result, never touched, and bound to the
  session's login id). A response that only extends the idle
  time, also one that reaches the browser after a refresh's answer, never
  brings older tokens back, and with Redis storage the session's ID does
  not change on a refresh. A session without a grant of its login is no
  login. With Redis storage a rolling save of the session keeps its
  previous record for the idle timeout (it holds no tokens): a request
  with the older cookie still opens it and saves it again. A grant record
  lives up to the issuing route's rolling timeout after it was last read (once
  less than half of that is left, a read extends it: a best-effort write,
  so a Redis that refuses writes still serves the session; never one a
  refresh replaced), never past the login's deadline. The two cookies together are some 340 bytes larger
  than one (cookie storage; about 130 with Redis): with large tokens, mind
  the request header limit (`large_client_header_buffers`, 8 KB per line
  by default).
- Each request with a valid session cookie is authenticated without calling
  the provider. The session's ID token is checked against `issuer` and the
  audience rules of §6.3 on every request, so a configuration change takes
  effect immediately.
- The session's scopes are the granted ones (§6.3); a route that requires
  more answers 403.
- The access token is refreshed shortly before it expires (a quarter of its
  lifetime, at most 10 s early), using `expires_in` or, without it, the
  `exp` of a JWT access token, or else an assumed lifetime of 300 s. With
  `refresh_tokens` on and a refresh token stored:
  - The Entra preset stores the original authorization request's scopes with
    the grant (when the route that starts the login or the one that
    completes it uses the preset) and includes them on refresh. This
    preserves the API resource even when another route handles the refresh.
    These are the requested scopes, not the granted ones: the provider's
    refresh contract accepts the originally requested scopes or a subset,
    and its `scope` answer usually omits `openid` and `offline_access`. The
    session still enforces the scopes the provider granted (`sc`); the
    stored request scopes never widen them.
  - One refresh per refresh token: requests carrying the same refresh
    token (any copy of the cookie, also one an idle touch rewrote) take a
    lock in turn (per node with cookie
    storage, in `kyorux_oidc_locks`, or `kyorux_oidc_state` when a custom
    nginx template does not declare it; in Redis with Redis storage, so
    every node shares it). During a reload that adds or removes
    `kyorux_oidc_locks`, old and new workers lock in different dictionaries
    and can refresh the same cookie session at once; the guide asks for a
    restart on the first upgrade to a build with it (in place, cookie
    storage) and explains the trade-off with logout records. The lock outlives any refresh and only its owner
    releases it; it counts as held only with more than 1 s left. Every
    provider call of the refresh (token endpoint, discovery, JWKS) ends
    before the lock's lifetime less 5 s: each read gets only what is left
    of that deadline (§7.3). A refresh past the deadline or that no longer
    owns the lock publishes nothing and is logged. The result is published
    only together with the ownership check (one Redis script; in the shared
    dictionary with nothing that yields in between), and so is the 5 s
    failure backoff. A published result is the committed one: the next owner
    reads it instead of calling the provider, so saving it in the session
    afterwards is safe. When it cannot be published, the session is saved
    only while the lock is still held. A request that waits longer than its share
    does not refresh again: it is a provider failure (503 with
    `forward_access_token`; otherwise the request goes on without an access
    token). With Redis, the lock's local expiry is counted from when its SET
    was sent, and a SET whose reply is lost is followed by a best-effort
    release (#227). The
    request that refreshes saves the grant and writes the new grant cookie;
    the others still carry the old grant, reuse the refreshed tokens (kept
    for 30 s, encrypted with a key derived from `session_secret` and bound
    to the session audience; every accepted secret, fallbacks included, can
    read them, and one that none can read means the session is superseded,
    so 503, never its own older grant) and give their browser that result's
    grant too. Redis readers wait for the refreshing request's grant cookie
    and return the configured outage status if publication stays incomplete.
    Every successful reader uses the same Redis record. With cookie storage,
    readers save the tokens in their own grant cookie. Both paths check for
    logout again before admitting the request. As a result, if the refreshing request's answer reaches
    the browser late (a slow upstream, a long poll) or never, the browser
    still gets the new tokens. When that result has
    itself been refreshed again since (short-lived tokens), they get the
    latest one, never tokens or scopes a later refresh replaced or
    narrowed. The refreshed session goes through the same checks as a stored one.
    This matters with providers that rotate refresh tokens and revoke the
    session on reuse.
  - A refreshed ID token, when present, is validated like the first one,
    with the same `sub` (OIDC Core §12.2); one that does not fit (signature,
    issuer, audience, subject, nonce, times) ends the login like a
    rejection, one that is not a usable token at all (malformed, or an
    algorithm this instance does not accept) is a provider failure, and so
    is one signed with a key this node cannot find yet (a rotation its JWKS
    cache has not caught up with), so the login is not ended for it (#227).
    A refresh that fails while the login is logged out is refused, and the
    request with it: the logout record is checked again before a request
    goes on with the earlier identity. A refresh whose answer arrives after
    a logout revokes the tokens it obtained when the refreshing route has
    `revoke_tokens_on_logout` (with that route's endpoint and token types;
    routes sharing a session are expected to share these settings). The `scope` of the refresh
    response can narrow the granted scopes, never widen them; an omitted one
    keeps them.
  - The provider rejects the refresh (400 or 401 with an OAuth `error`):
    the login ends like a logout (§6.5: every copy of its cookie, on every
    route that shares the session) and the request is
    treated as unauthenticated (login or 401). If the end cannot be
    recorded, the gateway logs the failure and still attempts local session
    cleanup.
  - Any other failure (unreachable, 5xx, 429, a 200 answer that is not a
    usable token response...): with
    `forward_access_token`, 503 (the upstream needs a valid token) and the
    session stays; otherwise the request continues with the session's
    identity and no access token; the session's idle time is extended as
    on any request, so a long outage never idles out a session in use. The failure is remembered for 5 s and checked again under the
    lock, so a throttling provider gets one call for a burst of requests.
  - A request whose shared refresh result was itself refreshed again more
    than 8 times within those 30 s, or whose later result cannot be read,
    gets 503 on every route, never the grant of an older generation.
  - An access token is never forwarded after its actual expiry, also when it
    comes from a shared refresh result or the provider returns an already
    expired one (then 503 with `forward_access_token` on a route that
    refreshes; a route that does not goes on without it).
  - The refreshed tokens are shared with the other requests before the
    session is saved, so a failed save does not make them reuse the old
    refresh token within those 30 s; the failure is logged.
- With `refresh_tokens = false` or no refresh token, the session lasts until
  its idle or absolute timeout; its access token is forwarded until it
  actually expires (the early refresh time does not apply) and then no
  longer, and the request goes on without it. Routes that differ only in
  `refresh_tokens` share the session: past the refresh time, a route that
  does not refresh follows the result another route's refresh of it
  produced (shared for 30 s, without asking the provider), so it never
  authorizes with a grant that refresh replaced or narrowed. A copy of the
  cookie older than that window keeps its own grant there.
- Idle and absolute timeouts are enforced by `lua-resty-session`. The touch
  threshold is zero (activity updates the identity cookie when its whole-second clock advances), and the rolling timeout at least four
  times the idle timeout (at most the absolute one), so an active session is
  always extended in time.
- A Redis session store that fails gives 503, not a new login, also for the
  routine save that extends a session. A command Redis rejects (for example
  under `maxmemory`) counts as a failure. An empty
  Redis `username` or `password` means none. With `redis.ssl_verify`, the
  certificate is checked against `redis.server_name`, or else `redis.host`
  (an IP address against the certificate's IP addresses; the name is also
  sent as SNI, an IP address included, and a certificate for a DNS name
  needs `redis.server_name` when `redis.host` is an IP address). A saved Redis
  record is capped at the login's deadline (lua-resty-session 4.2.0
  computes that TTL with its time arguments swapped; the plugin caps it,
  with what is left counted after connecting, so only the write's own delay
  can go past the deadline, and stores nothing once the login has ended). A
  save that replaces a record retires the old one in the same script,
  before storing the new one: a successful save always includes the
  retirement, and a failed one leaves the request as a storage outage. A
  refreshed grant that cannot be saved is an outage on every route, never a
  fallback to the earlier grant, whose scopes the refresh may have
  narrowed. A session record keeps at least the retention of the
  route that issued the login: a rolling save by a route with a shorter
  timeout does not end it early for the others (#227).

### 6.5 Logout (phase 2)

Before anything else, `POST <logout_path>` checks where it comes from
(#203). It answers 403 (`{"message":"Forbidden"}`, no `Set-Cookie`, the
session untouched) when its `Origin` is not in `logout_allowed_origins` and
either `Sec-Fetch-Site` is present and is neither `same-origin` nor `none`,
or `Origin` is present (`null` included) and does not match the request's
public origin. Hosts are compared lowercased, without one trailing dot,
IPv6 literals in brackets; ports must be 1-65535 and the default port of
the scheme is left out. The public origin is:

- From a client in `trusted_ips` that sends `X-Forwarded-Host`: that host
  only (never the internal `Host`), with `X-Forwarded-Port` when the host
  has no port. A comma-separated list or a repeated `X-Forwarded-Host`,
  `-Proto` or `-Port` gives 403: which entry is the public one cannot be
  known.
- Otherwise the `Host` header as received (with a trusted
  `X-Forwarded-Port` when it has no port).
- The scheme comes from a trusted `X-Forwarded-Proto`, or is `https` with
  TLS on the connection itself; then the `Origin` scheme must match. When
  neither tells it (a load balancer that terminates TLS and is not in
  `trusted_ips`: the gateway sees `http` while the browser sends
  `https://host`), only host and port are compared. This stays safe because
  browsers that send `Sec-Fetch-Site` mark a request between `http://host`
  and `https://host` as `same-site`, which the first condition refuses, and
  `Origin: null` never matches.

`X-Forwarded-*` from clients outside `trusted_ips` is ignored. Each refusal
logs one warning with the received `Origin`, `Sec-Fetch-Site`, `Host` and
trusted `X-Forwarded-Host` (control characters escaped, each cut to 200
bytes), the origin compared against, and a hint to configure `trusted_ips`
or `logout_allowed_origins` (no cookies or tokens). A request
with neither header (a server-side client, curl) is not a
browser on another site and goes on. `SameSite=Lax` already keeps the
cookie out of a cross-site `POST`; this check also covers `SameSite=None`,
sibling subdomains (same site, other origin) and browsers that ignore
`SameSite`.

Then `POST <logout_path>` opens the session whatever this route's own idle,
rolling and absolute timeouts (routes that share a session can have
different ones, and a session this route no longer accepts may still be
valid on another; the cookie is still authenticated). It first records the
logout of that login until the login's absolute deadline: in Redis with
Redis storage, which must not evict it (`maxmemory-policy noeviction`; any
other policy can evict these records, which carry a TTL); otherwise in the
node's `kyorux_oidc_state` shared dictionary (§7.1), which never evicts. If
the record cannot be written, the logout still attempts to end the session
and grant, clears the browser's session cookies and answers HTTP 503 with
an explicit partial-logout message. Provider revocation is still attempted
when configured. A new login can complete even if recording the previous
login's end fails. Once a record is written, every copy of the login's cookie,
including one from before a refresh, and a refresh already in progress are
refused. With cookie storage the record lives in the
node's shared memory: a configuration reload that keeps the dictionary's
size keeps it; a full stop and start of the gateway, or a reload that
resizes `kyorux_oidc_state`, loses it, and a copy of the cookie is then accepted
again on that node until its own timeout. With Redis storage it lives in
Redis. With Redis storage a session request reads two records besides the
session's own: its grant and this logout record. A session record is
replaced only by a rolling save (and kept for the idle timeout after it),
and it can end before its cookie does; an older copy of the cookie then
still authenticates but opens nothing.
The login id cookie (`<session cookie>_lid`, set at login, sealed with a key
derived from `session_secret` and bound to the session audience) still
names the login, so a logout with such a copy ends it everywhere too; a new
login does the same with a previous one. When the request carries the
session cookie and the session does not open, the logout goes on (it
clears the cookies) and logs `the session cookie did not open` at most once
a minute per worker and configuration (#229), unless the login id cookie
opens and names a login whose deadline has passed. A logout route whose
settings differ from the issuing route's gets there: with another Redis
database (or server) the login id cookie still opens, so the logout record
is written in that other database, where the issuing route never looks
(the log line adds `only its login id did`); with another `session_secret`
or `session_storage` no login is found and no record is written at all.
Either way copies of the cookie stay valid on the issuing route. The line
also appears on a correct deployment when a Redis session record ended
before its login (idle timeout) while the login id cookie still names it. A
cookie-stored session that timed out still opens at logout (the logout
ignores the timeouts), so it gives no warning. The
routes that log in and out must share those settings as well as the
session audience. It then optionally revokes the
tokens (with a copy from before a refresh, the tokens that refresh issued,
while its result is still shared), destroys
the session (with Redis storage, the record is deleted; with cookie storage
the browser cookie is cleared, but a copy of it stays valid on other nodes
until its idle or absolute timeout) or clears a session cookie that does
not open at all. The browser redirects to a configured or discovered
`end_session_endpoint` with the configured client ID and redirect URI
parameter names and, if enabled, an available `id_token_hint`. For
`cognito`, discovery can also supply the origin of `/oauth2/authorize`
as a fallback for `/logout`. If there is no provider endpoint, the gateway
redirects to `post_logout_redirect_uri` directly or answers 200. The gateway
uses explicit endpoint overrides if discovery fails, and clears the local
session. Other methods on that path are ordinary
requests. The callback and logout paths are reserved only on routes that run
the plugin: the route matching `redirect_uri` must be one of them.

## 7. Caches and calls to the provider

### 7.1 Storage

A shared dictionary `kyorux_oidc` (5 MB) is the cache: discovery
documents, JWKS, introspection results, used login states and refresh
results. Losing an entry there costs another call, with two exceptions
that need heavy cache churn within their lifetime: a used login state lost
before its pending login expires only weakens a second line of defence (the provider
accepts a code once, and the nonce binds the ID token), and a refresh result
lost within its 30 s makes a request with the old cookie refresh again,
which a provider that rotates refresh tokens rejects, ending that login
(§6.4). What must not disappear under pressure has its own dictionary,
`kyorux_oidc_state` (16 MB): logout records. Only requests of logged-in
users write there. Each login has one record, kept until its absolute deadline
plus five seconds. A capacity warning is logged when free slab pages fall to
20% or less. Verified new logins use an atomic counter in `kyorux_oidc` per
issuer, client and subject, with a one-minute TTL and a configurable limit
(`session_login_rate_limit`, default 20). A callback above the limit returns
429 before replacing any existing session. These counters may be evicted. Refresh
locks of cookie-stored sessions have a small dictionary of their own,
`kyorux_oidc_locks` (1 MB), so a state dictionary full of records never
stops refreshes (#228); it never evicts either. Document and introspection locks
live in the cache instead. Every write there uses `safe_add` or `safe_set`, so
nothing in it is evicted; a full dictionary refuses new entries. Login
replacement and local logout continue when a record cannot be written (§6.5).
A full dictionary gives up its expired entries at most once a second per
worker, since that sweep walks the whole dictionary. A
lock is a lease with an owner, and counts as held only with more than 1 s
left: a check and the write it protects are two dictionary calls with
nothing that yields in between, so another worker could only take the lease
inside that gap if it expired there, and it never has less than 1 s left.
This assumes no worker process is suspended for 1 s or more between the
two calls (the dictionary has no compare-and-set); a stall that long
(swap, a frozen VM) could let a late worker act on a lease that has passed
to another. The check reads the owner, the TTL and the owner again, so the
TTL it judges is never a successor's.
Discovery documents and JWKS are stored as one snapshot (document, fetch
time, a random write version and a generation id) and refreshed by one
writer per node under such a lock. The generation, which verified bearer
tokens and parsed keys are tied to, stays the same when a fetch stores a
byte-identical body again (SHA-256), so a refresh the provider answers with
the same bytes (anyone can force one per `jwks_refresh_min_interval` with a
random `kid`) drops nothing (#228). A different serialization of the same
keys, or the first write over a snapshot stored before this version,
advances it. The lock is kept in the cache and taken with an `add` that never fails for
lack of room (if something evicts it, its holder just publishes nothing:
there is never more than one publisher). Eviction removes the least
recently used entries first, and the ownership check reads the lease right
before the writes it protects (a read moves it to the most recently used
end: ngx_lua 0.10.32rc7 `ngx_http_lua_shdict.c:220`), so in the
microseconds before those writes another worker would have to evict every
other entry of the cache first. The fetch gets connect, send and read time (3 timeouts) plus
1 s, and the lock lasts 2 s longer, so even the shortest `timeout` leaves
the fetch its full time. A fetch stores nothing once its lock is lost,
and never replaces a snapshot another writer published while it ran; such
an answer only serves its own request.
Introspection answers are cached only if nothing was stored for the token
while it was asked, active ones only under their lock (§6.2 step 5 for the
writers without it); a call that could not take the lock (a full cache)
serves only its own request. Like `prometheus_metrics`, the configuration loader adds
`lua_shared_dict kyorux_oidc 5m`, `lua_shared_dict kyorux_oidc_state 16m`
and `lua_shared_dict kyorux_oidc_locks 1m` when the plugin is loaded and the operator has not declared them through
`nginx_http_lua_shared_dict` (`kong/conf_loader/init.lua`, marked
`-- Kyorux:`; a value can declare several, `a 5m; lua_shared_dict
kyorux_oidc_state 32m`, and only a whole zone name counts). A custom nginx
template that declares one in its `http` block keeps its own declaration,
and the other declaration of that zone is dropped, leaving any other zone
of the same value (`kong/cmd/utils/prefix_handler.lua`). A per-worker LRU sits in front of it for parsed keys.
Introspection results are written with `safe_set`: when the dictionary is
full they are not cached, rather than evicting JWKS, discovery documents or
the refresh limiters. Every response from the provider (discovery, JWKS,
introspection, token and revocation endpoints) is read with a 512 KB cap
while it arrives, never buffered whole first. After connecting, every read
goes through a bounded socket (`bounded_socket.lua`; a proxy's answer to
`CONNECT` is read before that, with the call's socket timeouts): a status, header or
chunk-size line is at most 8 KB, the status line and headers together at
most 64 KB (trailer fields the same, counted apart; chunk-size lines only
count against the size cap, #213), and
each read gets only what is left of the call's deadline (the caller's, or
connect, send and read timeouts in total), so a provider that drips its
answer cannot hold a request past it. Only a complete body is accepted: a
chunked or `Content-Length` body cut by the connection close, or shorter
than declared, and a close-delimited body whose read failed (a timeout)
are errors. The bounded socket also checks the framing of a chunked body
(RFC 9112 §7.1), which lua-resty-http does not (#209): each chunk-size line
is hex digits, optionally followed by chunk extensions, and ends in CRLF;
each chunk's data has exactly that size and is followed by CRLF; the
trailer section after the last chunk is read and its fields dropped
(RFC 9110 §6.5), within the same line limits and deadline. Any other
chunked body is an error. A connection goes back to the pool after a
chunked answer only when that answer ended cleanly and left nothing unread
in the socket's buffer, and never when the answer carries
`Connection: close`; otherwise it is closed. Bytes that arrive after a
correctly framed end, in a later read, are not seen, the same as after a
`Content-Length` body. A chunked answer that also carries `Content-Length`
is read as chunked (Transfer-Encoding overrides it, RFC 9112 §6.3) and its
connection is closed. A reused connection that fails while the request is
sent or before any byte of the answer arrives (closed, reset or timed out:
the provider or a load balancer closed it while idle) is retried once on a
new, unpooled connection within the same deadline, for GET calls
(discovery, JWKS) and introspection only, and a successful retry is logged
at `notice` level (nginx has already logged the failed read at `error`).
The code exchange, refresh and revocation are never retried, and never take
a pooled connection: each uses a new one, closed after the call (#213). Transport errors that would carry text from the provider (a
malformed status line) or from discovery (an endpoint URL, the issuer it
names) are logged as fixed messages, and endpoint URLs are logged as
scheme, host and port only: user info, path, query and fragment can all
carry credentials (#226). Answers are read with strict framing: a
`Content-Length` must be one decimal number, optionally surrounded by
spaces or tabs, also next to `Transfer-Encoding: chunked` (lua-resty-http
0.17.2 frames an HTTP/1.0 answer by its length and loops forever on a
negative one); an interim (1xx) answer is an error and its connection is
closed, never pooled; a JWKS must list its keys in a JSON array. Connect
and the TLS handshake get at most half of the call's remaining time (never
more than `timeout`), and each send and read call starts with what is left
as its timeout (nginx re-arms a timer after partial progress, so this
bounds each call, not the call as a whole). DNS resolution and a proxy's
CONNECT exchange are not covered by this deadline: they use the resolver's
and the socket's own timeouts.

Discovery documents and JWKS are keyed by URL and by the TLS and proxy
settings used to fetch them, so an instance with `ssl_verify = false` never
fills the cache of one that verifies TLS. Each stored document gets a
generation number, so workers notice a new fetch even within the same
second. The per-worker key cache uses the same settings and generation plus
a hash of the whole JWK. Endpoints advertised by discovery follow the same
`https` rule as configured URLs. Introspection results are keyed by plugin
instance and by a hash of everything that decides who answers (issuer,
endpoints, client, TLS and proxy settings), so a configuration change never
reuses answers given to the old one; each answer also keeps its storage
time and is used only while it is within the TTL configured now. Tokens are
never used as keys in clear; introspection keys use `sha256(token)`.

### 7.2 JWKS refresh and rotation

- Fetched on first use. After `jwks_cache_ttl` the cached document keeps
  being served while one request per node refreshes it in the background
  (a timer).
- A token with an unknown `kid` triggers one forced refresh, at most once per
  `jwks_refresh_min_interval` per JWKS URL and node (a lock in the shared
  dictionary). Between refreshes, unknown `kid`s are rejected without calling
  the provider. This stops random-`kid` tokens from turning the gateway into a
  load generator against the provider. (The fork evaluated in §1 has no such
  limit: `lua-resty-openidc` refetches the JWKS on every unknown `kid`.)
- If a refresh fails, the previous JWKS stays in use for up to 24 hours,
  with an error logged once per minute. Requests that wait for a refresh in
  progress check the age of what they get against their own instance's
  TTL.

### 7.3 Provider unavailable

When the provider cannot be reached and no usable cached data exists, the
request gets `provider_unavailable_status`, **503** by default. Not 401: an
outage must not look like bad credentials to clients and monitoring. The
response carries no `WWW-Authenticate` error, and the handler logs the cause at
most once per minute per worker, plugin instance and method, for up to 1,000
such pairs per worker (an older pair dropped from that list can log again
sooner); certificate verification failures are logged by the provider client
under their own throttle (below). With `anonymous` set, an outage still
answers `provider_unavailable_status`: it never downgrades users to the
anonymous consumer.

For a certificate chain verification failure during the TLS handshake
(with `ssl_verify` on), the transport logs the provider host, TLS error and
a hint to check `lua_ssl_verify_depth` (default 3) and
`lua_ssl_trusted_certificate`, at most once per minute per host, port and
TLS settings (verification, proxies) on each node, also for background
refreshes. Other handshake failures (including a certificate for another
host name) are returned as `TLS handshake failed: <error>` and logged by
the callers like any other provider error. Clients receive the same outage
response when no usable data is cached.

Other implementations differ. `lua-resty-openidc` 1.9.3 recommends 503 for an
unreachable introspection endpoint, and APISIX follows it for introspection and
logout, while it returns 401 when discovery fails during JWT validation.
Envoy's `jwt_authn` returns 401 when the JWKS fetch fails. Kyorux follows the
library's recommendation for every call to the provider.

## 8. Identity mapping

- **Credential**: `{ id = <issuer> .. "|" .. <sub>, consumer_id = ... }`.
  `X-Credential-Identifier` is `sub`, as with other authentication plugins.
  The token table itself is never modified.
- **Consumer**: when `consumer_claim` is set, the first claim present (not
  absent and not `null`) is looked up through `kong.cache` by each field in
  `consumer_by`: a string, or a number converted with Lua's `tostring`
  (`1.0` gives `1`, large values use exponent notation and integers beyond
  2^53 lose precision when the JSON is decoded; use string claims for
  identifiers). A present claim of any other shape, or empty, matches no
  consumer; the next claim is not tried. No match with
  `consumer_required = true` gives 401 (or the `anonymous` consumer if set).
- **Groups**: `groups_claim` sets `kong.ctx.shared.authenticated_groups`, so
  `acl` with `allow`/`deny` works without consumers.
- **Anonymous and multiple plugins**: same semantics as the other
  authentication plugins (`anonymous` set means "logical OR" with them).
  Installing the anonymous consumer clears `kong.ctx.shared.authenticated_groups`
  and `ngx.ctx.authenticated_groups`, so groups an earlier plugin set without
  a credential never apply to it.
- Plugin data for other plugins: `kong.ctx.shared.kyorux_oidc = { claims,
  scopes, method, credential }` (the token itself is not exposed).

## 9. Security rules

### 9.1 Responses

- 401: `WWW-Authenticate: Bearer realm="kyorux", error="invalid_token"` (or no
  `error` when no token was sent). Fixed strings only, never library error
  text.
- 403: `error="insufficient_scope", scope="<required scopes>"`.
- Bodies use `kong.response.error`, with no detail on why a token failed.

### 9.2 Headers

- Every header named in `upstream_headers`, `forward_access_token` and
  `forward_id_token` is **removed from the incoming request** before the plugin
  decides anything, so a client can never inject it, even when the claim is
  missing. Removal matches names case-insensitively, with hyphens and
  underscores treated as equivalent. The same matching applies to destination
  validation and the standard identity headers cleared by the plugin.
  The client's `Authorization` header is read before that, so
  `forward_access_token = Authorization` does not hide bearer tokens from
  the plugin.
- With `hide_credentials = true`, the `Authorization` header (when it carries
  a bearer token) and the cookies of every instance of the plugin, whatever
  their prefix (`*_oidc_<8 hex>`, `*_oidc_<8 hex>_g`, `*_oidc_<8 hex>_login`
  and, with Redis, `*_oidc_<8 hex>_lid`, each with
  chunks 2 to 9, matched case-insensitively like nginx does), are not sent
  upstream on any path and
  on every route with the plugin, bearer-only routes included: success,
  skipped preflight, logical OR with another plugin, or the anonymous
  consumer.
- A skipped preflight that no other plugin authenticated also loses the
  standard identity headers (`X-Consumer-*`, `X-Credential-Identifier`,
  `X-Anonymous-Consumer`, `X-Consumer-Groups`, `X-Authenticated-Groups`). When this plugin sets
  the identity, the client's `X-Consumer-Groups` and
  `X-Authenticated-Groups` are removed too; `acl`, which runs after it,
  sets its own. When another plugin authenticated the request (logical OR
  with `anonymous`, or a skipped preflight), the identity headers are that
  plugin's, with any underscore variants of those identity headers removed.
  The client's `X-Consumer-Groups` is removed (no bundled
  authentication plugin sets it before this one), and so is
  `X-Authenticated-Groups` unless that plugin established groups (the
  `session` plugin sets it with them).
- The groups the plugin sets always belong to its own credential: groups
  set by a plugin that ran earlier on the same request are replaced, with an
  empty list when the claim is missing.

### 9.3 Logging

Tokens, codes, secrets and cookies are never logged. Debug logs identify a
token by the first 12 hex characters of its SHA-256. The callback URL carries
`code` and `state` in the query string. Kyorux's default proxy access log
already drops query strings (#61), but nginx appends the request line to every
`error.log` entry written while serving a request, so every plugin log line
written while serving a callback, including provider outage lines and the
configuration warnings of a worker's first request, is written from a
timer (`ngx.timer.at(0, ...)`), as the Admin API audit log
does; if no timer can be created the line is dropped. Responses from the
provider are never logged: only statuses and OAuth error codes from a fixed
alphabet.

### 9.4 No path filters

The plugin has no "skip these paths" option. Unanchored patterns matched
against the URI were a source of authentication bypasses in the evaluated
plugin. Operators attach the plugin to the routes that need it, or use a
separate route without it for public paths. The migration guide shows how.

### 9.5 Algorithms and keys

- No `none`, no HMAC (a JWKS public key must never be usable as an HMAC
  secret). This applies to ID tokens too.
- `PS*` signatures must use a salt as long as the digest (RFC 7518 §3.5).
- `kty`/`crv` must match `alg`. JWKs containing private key material, or
  whose `use` or `key_ops` exclude verification, are ignored.

## 10. Compatibility and limits

- New, opt-in plugin, enabled through `plugins = bundled`. No change for
  existing configurations. No database migration (phase 1 and 2 keep no state
  in the database).
- Traditional, DB-less and hybrid mode. In hybrid mode, data planes need a
  Kyorux version that ships the plugin; older ones reject it with the standard
  plugin compatibility check.
- Protocols: `http`, `https`, `grpc`, `grpcs` for `bearer` and
  `introspection`; `http`, `https` only for `session` and
  `authorization_code` (the schema rejects them on gRPC-only routes, and
  gRPC requests are never redirected to login). No stream routes.
- Refresh coordination and single-use `state` are per node with cookie
  storage; deployments with several nodes and providers that revoke on
  refresh token reuse should use Redis storage or session affinity.
- When access tokens live less than a request can take (a long poll that
  starts during one refresh and is answered after the next), that
  request's answer can give the browser the grant of the earlier refresh
  after the later one's: with cookie storage the browser then refreshes
  with a replaced refresh token once the shared result is gone (30 s), and
  a provider that rotates refresh tokens ends the login; with Redis the
  earlier grant's record is gone after 30 s and the browser logs in again.
  Token lifetimes of a few minutes or more avoid it.
- Changes to inherited files, all marked `-- Kyorux:`: `kong/constants.lua` (bundled
  list), `kong/conf_loader/init.lua` (shared dictionary), the rockspec.
- The dependency bumps in §11 can change behavior for custom plugins that use
  the same libraries; they get rows in `docs/compatibility.md`.
- Priority `1050`: after `key-auth` (1250) and `jwt` (1450), before `acl`
  (950) and `rate-limiting` (910).

## 11. Dependencies

| Library | Phase | 3.9.4 baseline | Needed | License | Notes |
|---|---|---|---|---|---|
| `lua-resty-http` | 1 | 0.17.2 | as is | BSD-2-Clause | Already shipped |
| `lua-resty-openssl` | 1, 2 | 1.6.4 | 1.10.0 | BSD-2-Clause | Supports OpenResty 1.31.8 (#141) |
| `lua-resty-jwt` | none | 0.2.3 (pulled in by `lua-resty-gcp`) | 0.4.0 | Apache-2.0, has a NOTICE file | Not used by the plugin. 0.4.0 is a security release (algorithm confusion, JWE forgery). It provides the same modules as 0.2.3 and replaces it for the GCP vault, which only signs RS256 tokens |
| `lua-resty-session` | 2 | 4.1.5 | 4.2.0 | BSD-2-Clause | Also used by the bundled `session` plugin; 4.2.0 adds an opt-in revocation store |
| `lua-resty-redis` | 2 | 0.34 (OpenResty bundle) | as is | BSD-2-Clause | Refresh lock and used `state` records with Redis storage |

The bumps were first made to meet `lua-resty-openidc` 1.9.3's declared
requirements (D6). After D8 they stay for their own value: OpenResty 1.31.8
support and the security fixes, verified with the `session`, `jwt`, `acme`,
GCP vault and Kyorux encryption specs.

### Attribution and NOTICE

- Phase 1 is written from scratch. It uses gateway code already covered by the
  existing NOTICE.
- No code is taken from the archived community plugin. If a later change does
  reuse any of it (Apache-2.0), the files keep its license header, carry a
  modification note, and NOTICE gains an entry for it. The owners agree the
  wording before the public launch (#136).
- Phase 2 adds to NOTICE the copyright line of `lua-resty-jwt` and the full
  text of its NOTICE file, as section 4(d) of the Apache License requires,
  and lists it in `COPYRIGHT`, like the other bundled Lua libraries. No code
  of `lua-resty-openidc` is included. BSD-licensed libraries are listed in
  `COPYRIGHT` and the SBOM, as today.
- The plugin itself is Apache-2.0, like the rest of the gateway, and is part
  of the open-source release (#136). No part of it is reserved for a
  commercial tier.

## 12. Migration from the archived community plugin

`docs/guides/oidc.md` includes a field mapping table, for example:

| Community field | `kyorux-oidc` |
|---|---|
| `discovery` | `issuer` (or `discovery_url`) |
| `bearer_only = "yes"` | `auth_methods = ["bearer"]` or `["introspection"]` |
| `bearer_jwt_auth_enable`, `bearer_jwt_auth_allowed_auds` | `auth_methods` contains `bearer`, `audiences` |
| `ssl_verify = "no"` | `ssl_verify = true` (default); a warning if set to `false` |
| `filters`, `ignore_auth_filters` | Separate routes (§9.4) |
| `validate_scope`, `scope` | `required_scopes` |
| `header_names` + `header_claims` | `upstream_headers` |
| `X-Userinfo`, `X-Access-Token`, `X-ID-Token` (on by default) | Off by default; `upstream_headers`, `forward_access_token`, `forward_id_token` |
| `logout_path = "/logout"` (default, GET) | `logout_path` unset by default, POST only |

The guide also covers registering `redirect_uri` at the provider, since the
community plugin derived it from the request path.

## 13. Phases

| Phase | Content | New dependencies | Closes |
|---|---|---|---|
| 1 | `bearer`, `introspection`, scopes, consumer and groups mapping, upstream headers, shared cache | None | #71, #105 |
| 2 | `authorization_code` with PKCE, `session` (cookie and Redis), refresh, logout | None (version bumps in §11) | #182 part 1 |
| 3 | `private_key_jwt`, DPoP, mTLS-bound tokens, PAR, `form_post`, back-channel logout | per feature | new issues |

Order of PRs: this spec; the `lua-resty-openssl` and `lua-resty-session`
bumps; phase 1; phase 2. Each has its own specs.

## 14. Test plan

The gateway's spec helpers (busted), in `spec/03-plugins/46-kyorux-oidc/`, run with
`kyorux/dev/run-specs.sh`. External services follow the Pongo pattern:
containers started next to the test gateway, only for this suite.

### 14.1 Unit

- `01-schema_spec`: required fields per method, `audiences` non-empty, HMAC and
  `none` rejected, `https` rule, secrets referenceable, entity checks.
- `02-jwt_spec`: claim checks with leeway, `aud` as string and array, scopes
  as string and array, `kid` selection, `kty`/`alg` mismatch, algorithm
  confusion (an RS256 public key used as HS256 secret), `alg: none`,
  non-canonical encodings, oversized token.
- `04-login_spec`: original URL sanitizing (`//evil`, `/\evil`,
  `https://evil`, `%2F%2Fevil`, CRLF, overlong input), ID token audience
  rules, session secrets, cookie filtering, session and Redis options,
  refresh timing, refreshed-session markers.

### 14.2 Integration with a mock provider

A Lua mock provider in `spec/fixtures/kyorux-oidc/` (served by the test
nginx, like `mock_upstream`) that signs tokens with test keys and counts
requests. It covers what a real provider cannot easily produce:

- discovery issuer mismatch; JWKS with two keys; key rotation (old `kid`
  rejected after removal, new `kid` accepted after one refresh);
- 1,000 tokens with random `kid`s: at most one JWKS fetch per
  `jwks_refresh_min_interval`;
- provider down with and without cached JWKS (503 vs. stale keys);
- introspection: active, inactive, non-boolean `active`, slow endpoint and
  timeout, cache hits, negative cache, concurrent misses share one call;
- header injection: client-sent `upstream_headers` names are removed;
- logs: no token, code or secret in `error.log` or the access log;
- browser login (`06-login-flow_spec`): the full authorization code flow
  with the mock token endpoint, ID token rejections, replayed and forged
  `state`, provider `error`, repeated parameters, RFC 9207 `iss`, reserved
  callback and logout with a bearer token or `anonymous`, token endpoint
  outage and oversized answers, scopes omitted by the provider, refresh
  (single refresh and single cookie write for concurrent requests,
  rejection, outage), logout with revocation, unresolved session secret,
  public clients.

### 14.3 Integration with Keycloak

Keycloak (`quay.io/keycloak/keycloak`, pinned by digest, Apache-2.0) in dev
mode with a realm imported from `spec/fixtures/kyorux-oidc/realm.json`, added
to `kyorux/dev/services.sh` behind a flag (`up --with-oidc`) so other suites
do not pay its start-up time. These specs carry the busted tag `#keycloak`;
the mock-provider specs (§14.2) do not.

- Client credentials token: route A (scope `orders:read`) 200, route B
  (`orders:write`) 403, no token 401, expired token 401 (#105 acceptance).
- Introspection of the same token, and of a revoked one.
- Browser flow, scripted with an HTTP client that follows redirects and posts
  the Keycloak login form: 302 with `state`, `nonce` and `code_challenge`;
  callback; session cookie; 200 with upstream headers.
- Negative flow cases: replayed callback (`state` reuse), tampered `state`,
  wrong `nonce`, missing `code_verifier`, provider `error` parameter.
- Refresh after access token expiry (short token lifetime in the realm);
  logout with `id_token_hint`.
- Session across workers (`nginx_worker_processes = 2`) and across two Kyorux
  nodes with cookie storage; Redis storage with the existing Redis service.
- Modes: PostgreSQL, DB-less, hybrid (CP + DP).

### 14.4 Other checks

- Dependency PR: the `session`, `jwt` and `acme` suites on branch and
  `main`, compared by `not ok` lines.
- Both OpenResty versions once #141 lands.
- Performance with `kyorux/perf/`: bearer validation with a warm cache must
  stay within 20 % of the bundled `jwt` plugin's latency overhead.
- CI, agreed in #182:
  - Unit and mock-provider specs go into `kyorux/dev/ci-specs.txt` and run
    with the regular PR specs (they need no extra service).
  - Keycloak specs run on release tags (`v*`), in the release specs job, with
    Keycloak started only for them. Locally: `services.sh up --with-oidc` and
    `run-specs.sh` with the suite path.
  - No new nightly job. A general plugin suite in CI is a separate issue.

### 14.5 Deliverables

Plugin, specs, `docs/guides/oidc.md` (setup for Keycloak, Entra ID, Cognito,
Okta, Auth0; migration table), `CHANGELOG-KYORUX.md`, `docs/compatibility.md`
rows for phase 2 dependency changes, NOTICE update in phase 2, and a Docker
Compose example in `kyorux/examples/oidc/` (Kyorux, Keycloak, an echo backend,
a decK file).

## 15. Decisions

Agreed by the owners in #182 (D1 to D7).

| # | Question | Decision |
|---|---|---|
| D1 | Name | `kyorux-oidc`. `openid-connect` is the Enterprise plugin's name; a decK file written for it would load and then behave differently. |
| D2 | License and tier | Apache-2.0, part of the open-source gateway, including resource-server validation (#71). |
| D3 | One plugin or two for #71 and the login flow | One plugin; #71 is phase 1 (§13). |
| D4 | Provider unreachable, nothing cached | `provider_unavailable_status`, default 503 (§7.3). |
| D5 | Bundled or separate rock | Bundled in `kong/plugins/kyorux-oidc/`. |
| D6 | Dependency pins of `lua-resty-openidc` | Met as declared: bump `lua-resty-openssl` and `lua-resty-session` in their own PR (§11). The library itself is no longer used (D8); the bumps stay. |
| D7 | Keycloak in CI | Mock-provider specs on PRs; Keycloak specs on `v*` tags (§14.4). |
| D8 | Browser login on `lua-resty-openidc` | Proposed in #184, pending the owners' review: replaced during review of #184 by the plugin's own implementation on `lua-resty-session` (§6.3). Review found problems the library's options could not fix: the session cookie rewritten before the plugin could coordinate refreshes, unbounded reads of token and JWKS responses, provider response bodies in error messages, worker-wide logger and JWT leeway changes, a separate JWKS cache keyed without TLS settings, and token endpoint outages reported as failed logins. |
