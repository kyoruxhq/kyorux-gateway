# Configure Microsoft Entra ID for kyorux-oidc

Use a single-tenant app registration as both the Web client and the API
resource for this example. Follow the [shared gateway setup](https://kyorux.com/docs/guides/oidc/#shared-setup-for-provider-examples)
for Routes, application commands, KyUI and smoke tests.

## Set up Microsoft Entra ID

1. Under **Entra ID > App registrations**, register an app for accounts in
   this organizational directory only. In **Authentication**, add the
   **Web** platform and register `https://portal.example.com/callback` and
   `https://portal.example.com/signed-out` as redirect URIs. The latter is
   the destination after RP-initiated logout. In **Certificates & secrets**,
   create a client secret and store its **Value** as `ENTRA_CLIENT_SECRET`.
   [Web app registration](https://learn.microsoft.com/en-us/graph/auth-register-app-v2),
   [Microsoft OIDC sign-out](https://learn.microsoft.com/en-us/entra/identity-platform/v2-protocols-oidc#send-a-sign-out-request).
2. Under **Expose an API**, set an Application ID URI such as
   `api://22222222-2222-4222-8222-222222222222` and add the delegated scope
   `Orders.Read`. In the Microsoft Graph app manifest set
   `api.requestedAccessTokenVersion` to `2`. For this registration
   requesting its own scope, use `22222222-2222-4222-8222-222222222222/Orders.Read`
   in the authorization request. If a separate client obtains tokens,
   grant it the API's delegated permission, obtain the applicable consent,
   and request the API's full scope URI. The access token's v2 `aud` is the
   API's Application (client) ID, and `scp` contains `Orders.Read`.
   [Expose an API](https://learn.microsoft.com/en-us/entra/identity-platform/quickstart-configure-app-expose-web-apis),
   [app manifest](https://learn.microsoft.com/en-us/entra/identity-platform/reference-microsoft-graph-app-manifest),
   [delegated access](https://learn.microsoft.com/en-us/entra/identity-platform/delegated-access-primer),
   [access token claims](https://learn.microsoft.com/en-us/entra/identity-platform/access-token-claims-reference).
3. Use the **Directory (tenant) ID** in the issuer
   `https://login.microsoftonline.com/<tenant-id>/v2.0` and the
   **Application (client) ID** in `client_id`. Confirm the issuer in the
   tenant-specific discovery document. Request `openid`, `profile`,
   `offline_access` and the API scope in the code flow with PKCE.
   [Authorization code flow](https://learn.microsoft.com/en-us/entra/identity-platform/v2-oauth2-auth-code-flow).
4. For an optional ACL, create an app role with value `orders-reader` and
   allowed member type **Users/Groups**. Under **Enterprise applications**,
   select the app and assign that role in **Users and groups**. The example
   maps the `roles` claim. If using directory groups instead, configure the
   group claim on the registration issuing the relevant token and use the
   `groups` preset default. The ACL then matches group object IDs. For
   group overage Entra omits `groups`, so the gateway's group ACL denies
   rather than looking up membership in Microsoft Graph.
   [App roles](https://learn.microsoft.com/en-us/entra/identity-platform/howto-add-app-roles-in-apps),
   [group claims](https://learn.microsoft.com/en-us/entra/architecture/customize-tokens).

## Configure the gateway

This example uses Redis for browser sessions because Entra tokens can make
the cookie large. Point `redis.host` to your session store and configure
its TLS trust and credentials as needed. The [Redis session configuration](https://kyorux.com/docs/guides/oidc/#cookie-or-redis-sessions)
describes the additional fields.

### decK

Save as `oidc-entra.yaml` and apply it with `oidc-routes.yaml`.

```yaml
_format_version: "3.0"
plugins:
  - name: kyorux-oidc
    route: oidc-example-portal
    config:
      provider: entra
      issuer: https://login.microsoftonline.com/11111111-1111-4111-8111-111111111111/v2.0
      auth_methods: [session, authorization_code]
      client_id: 22222222-2222-4222-8222-222222222222
      client_auth_method: client_secret_post
      client_secret: "{vault://env/entra-client-secret}"
      redirect_uri: https://portal.example.com/callback
      scopes: [openid, profile, offline_access, 22222222-2222-4222-8222-222222222222/Orders.Read]
      groups_claim: roles
      session_storage: redis
      redis:
        host: redis.example.com
        ssl: true
        ssl_verify: true
      session_secret: "{vault://env/oidc-session-secret}"
      logout_path: /logout
      post_logout_redirect_uri: https://portal.example.com/signed-out
  - name: kyorux-oidc
    route: oidc-example-api
    config:
      provider: entra
      issuer: https://login.microsoftonline.com/11111111-1111-4111-8111-111111111111/v2.0
      auth_methods: [bearer]
      audiences: [22222222-2222-4222-8222-222222222222]
      required_scopes: [Orders.Read]
      groups_claim: roles
```

### Admin API with curl

After creating the shared Routes, run these requests with the `oidc_admin`
curl helper from the shared setup.

```bash
oidc_admin "$ADMIN_URL/routes/oidc-example-portal/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "entra",
    "issuer": "https://login.microsoftonline.com/11111111-1111-4111-8111-111111111111/v2.0",
    "auth_methods": ["session", "authorization_code"],
    "client_id": "22222222-2222-4222-8222-222222222222",
    "client_auth_method": "client_secret_post",
    "client_secret": "{vault://env/entra-client-secret}",
    "redirect_uri": "https://portal.example.com/callback",
    "scopes": ["openid", "profile", "offline_access", "22222222-2222-4222-8222-222222222222/Orders.Read"],
    "groups_claim": "roles",
    "session_storage": "redis",
    "redis": {
      "host": "redis.example.com",
      "ssl": true,
      "ssl_verify": true
    },
    "session_secret": "{vault://env/oidc-session-secret}",
    "logout_path": "/logout",
    "post_logout_redirect_uri": "https://portal.example.com/signed-out"
}}
JSON

oidc_admin "$ADMIN_URL/routes/oidc-example-api/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "entra",
    "issuer": "https://login.microsoftonline.com/11111111-1111-4111-8111-111111111111/v2.0",
    "auth_methods": ["bearer"],
    "audiences": ["22222222-2222-4222-8222-222222222222"],
    "required_scopes": ["Orders.Read"],
    "groups_claim": "roles"
}}
JSON
```

### KyUI

Select **Microsoft Entra ID**. Set `client auth method` to
`client_secret_post` on the browser plugin. Under **Advanced
configuration**, select `redis` in `session storage` and enter
`{"host":"redis.example.com","ssl":true,"ssl_verify":true}` in `redis`.
On both plugins, set **Advanced configuration > groups claim** to `roles`
when using app roles. The default `scope claims` list already includes
`scp`. Leave it at the default for delegated tokens.

## Verify and troubleshoot

- Run the shared browser and API checks using a delegated access token
  for `Orders.Read`. If the API returns 401, check that the token comes from
  this tenant and uses the API client ID for its audience. Check the API's
  requested token version and scope if you received a v1 token or a token
  for Microsoft Graph. A missing delegated scope or ACL role gives 403.
  App-only tokens carry application roles and do not satisfy this
  example's delegated scope check.
- For callback errors, check the exact **Web** redirect URI, the secret
  value and expiry, user or admin consent, and tenant sign-in policies.
  Provider logout uses the discovered endpoint and a registered Web
  redirect URI. An account picker can still appear after sign-out.
- The `entra` preset resends the original requested scopes on refresh.
  Keep scopes for one API resource in the login configuration and request
  `offline_access`. Live QA verified direct refresh with the original API
  scopes, browser ACLs and logout. Automatic gateway session refresh for
  Entra is covered by mock-provider specs. The preset rejects RFC 7662
  introspection.
