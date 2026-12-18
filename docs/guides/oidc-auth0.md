# Configure Auth0 for kyorux-oidc

Use an Auth0 Regular Web Application for browser sign-in and a custom Auth0
API for JWT access tokens. Follow the [shared gateway setup](https://kyorux.com/docs/guides/oidc/#shared-setup-for-provider-examples)
for Routes, application commands, KyUI and smoke tests.

## Set up Auth0

1. Under **Applications > Applications**, create a **Regular Web
   Application**. Enable the connection your users sign in with. In
   **Settings**, add `https://portal.example.com/callback` to **Allowed
   Callback URLs** and `https://portal.example.com/signed-out` to **Allowed
   Logout URLs**. Enable the Authorization Code and Refresh Token grants.
   Choose RS256 for the application's ID token signing algorithm in the
   advanced OAuth settings. If using the Management API, set
   `jwt_configuration.alg` to `RS256`. Under **Credentials**, select
   **Client Secret (Post)** as the authentication method. Copy the client ID
   and store the client secret as `AUTH0_CLIENT_SECRET`.
   [Application settings](https://auth0.com/docs/get-started/applications/application-settings),
   [application authentication](https://support.auth0.com/center/s/article/authentication-method-configuration-limitations-for-auth0-applications).
2. Under **Applications > APIs**, create an API with the identifier
   `https://api.example.com/orders` and RS256 signing. Add the permission
   `orders:read` and enable **Allow Offline Access** in the API settings.
   Request the API identifier in the authorization request's `audience`
   parameter. Request `openid profile offline_access orders:read`. If you
   enable RBAC, grant the permission to your test user's role.
   [API settings](https://auth0.com/docs/get-started/apis/api-settings),
   [refresh tokens](https://auth0.com/docs/secure/tokens/refresh-tokens/get-refresh-tokens),
   [API RBAC](https://auth0.com/docs/get-started/apis/enable-role-based-access-control-for-apis).
3. Copy `issuer` from the tenant's OpenID configuration. Preserve the
   trailing slash, for example `https://example-tenant.us.auth0.com/`. Use
   the same tenant or custom domain when obtaining tokens.
4. For an optional ACL, assign a role such as `orders-reader`. Deploy a
   Post Login Action, add it to the Login flow and scope it to your client
   or API. Have it read roles from `event.authorization.roles` when present
   and write the array to `https://claims.example.com/roles` with both
   `api.idToken.setCustomClaim` and `api.accessToken.setCustomClaim`.
   This claim is independent of the API's `scope` or optional
   `permissions` claim.
   [Custom claims](https://auth0.com/docs/secure/tokens/json-web-tokens/create-custom-claims),
   [Post Login Action API](https://auth0.com/docs/actions/reference/post-login/post-login-api-object).

## Configure the gateway

### decK

Save as `oidc-auth0.yaml` and apply it with `oidc-routes.yaml`.

```yaml
_format_version: "3.0"
plugins:
  - name: kyorux-oidc
    route: oidc-example-portal
    config:
      provider: auth0
      issuer: https://example-tenant.us.auth0.com/
      auth_methods: [session, authorization_code]
      client_id: example-auth0-web-client
      client_auth_method: client_secret_post
      client_secret: "{vault://env/auth0-client-secret}"
      redirect_uri: https://portal.example.com/callback
      scopes: [openid, profile, offline_access, orders:read]
      extra_auth_params:
        audience: https://api.example.com/orders
      groups_claim: https://claims.example.com/roles
      session_secret: "{vault://env/oidc-session-secret}"
      logout_path: /logout
      post_logout_redirect_uri: https://portal.example.com/signed-out
  - name: kyorux-oidc
    route: oidc-example-api
    config:
      provider: auth0
      issuer: https://example-tenant.us.auth0.com/
      auth_methods: [bearer]
      audiences: [https://api.example.com/orders]
      required_scopes: [orders:read]
      groups_claim: https://claims.example.com/roles
```

### Admin API with curl

After creating the shared Routes, run these requests with the `oidc_admin`
curl helper from the shared setup.

```bash
oidc_admin "$ADMIN_URL/routes/oidc-example-portal/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "auth0",
    "issuer": "https://example-tenant.us.auth0.com/",
    "auth_methods": ["session", "authorization_code"],
    "client_id": "example-auth0-web-client",
    "client_auth_method": "client_secret_post",
    "client_secret": "{vault://env/auth0-client-secret}",
    "redirect_uri": "https://portal.example.com/callback",
    "scopes": ["openid", "profile", "offline_access", "orders:read"],
    "extra_auth_params": {
      "audience": "https://api.example.com/orders"
    },
    "groups_claim": "https://claims.example.com/roles",
    "session_secret": "{vault://env/oidc-session-secret}",
    "logout_path": "/logout",
    "post_logout_redirect_uri": "https://portal.example.com/signed-out"
}}
JSON

oidc_admin "$ADMIN_URL/routes/oidc-example-api/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "auth0",
    "issuer": "https://example-tenant.us.auth0.com/",
    "auth_methods": ["bearer"],
    "audiences": ["https://api.example.com/orders"],
    "required_scopes": ["orders:read"],
    "groups_claim": "https://claims.example.com/roles"
}}
JSON
```

### KyUI

Select **Auth0**. On the browser plugin, set `client auth method` to
`client_secret_post` and enter `{"audience":"https://api.example.com/orders"}`
as JSON in **Advanced configuration > extra auth params**. On each plugin,
enter the namespaced claim in **Advanced configuration > groups claim** if
using an ACL. The API example checks the delegated `scope` claim. If you
choose to enforce RBAC `permissions` instead, enable **Add Permissions in
the Access Token** on the API and set **Advanced configuration > scope
claims** to `permissions` on its own line on the API plugin.

## Verify and troubleshoot

- Run the shared browser and API checks. Use a user authorization code
  grant that requests the custom audience and `orders:read`. Omitting the
  audience can produce a token for Auth0 UserInfo that the API rejects.
  If the browser callback returns 401, check the exact issuer, ID token
  signing algorithm and client authentication method.
- Keep the browser session active across access-token expiry to check
  refresh. If no refresh token is issued, check the app grant, API offline
  access and requested `offline_access` scope. For provider logout,
  confirm discovery advertises the OIDC end-session endpoint. Enable
  **RP-Initiated Logout End Session Endpoint Discovery** in the tenant
  settings if needed, then check the allowed logout URL.
  [Auth0 OIDC logout](https://auth0.com/docs/authenticate/login/logout/log-users-out-of-auth0).
- The preset rejects introspection. If you enable `revoke_tokens_on_logout`
  and a compatible revocation endpoint is configured or discovered, the
  preset revokes only the refresh token. The live checks exercised browser
  ACLs, Redis-backed refresh, provider logout and direct refresh-token
  revocation. A TLS-related 503 calls for checking the gateway trust chain
  and verification depth while keeping TLS verification enabled.
