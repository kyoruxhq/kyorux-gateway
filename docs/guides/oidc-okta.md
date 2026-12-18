# Configure Okta for kyorux-oidc

Use an Okta OIDC Web Application and a custom authorization server. Follow
the [shared gateway setup](https://kyorux.com/docs/guides/oidc/#shared-setup-for-provider-examples)
for Routes, application commands, KyUI and smoke tests.

## Set up Okta

1. In **Applications > Applications**, create an **OIDC - OpenID Connect**
   integration of type **Web Application**. Enable Authorization Code and
   Refresh Token. Register `https://portal.example.com/callback` as a
   sign-in redirect URI and `https://portal.example.com/signed-out` as a
   sign-out redirect URI. Assign the app to your users or their groups.
   Select **Client secret** authentication and enable PKCE verification.
   Copy the client ID and store its secret as `OKTA_CLIENT_SECRET`.
   [Create an OIDC integration](https://help.okta.com/en-us/content/topics/apps/apps_app_integration_wizard_oidc.htm),
   [client authentication](https://developer.okta.com/docs/api/openapi/okta-oauth/guides/client-auth/).
2. In **Security > API > Authorization Servers**, create a custom
   authorization server or configure the existing `default` server. Set
   the audience to `api://orders` for this example and create an
   `orders.read` scope. Add an access policy for the web app with a rule
   allowing its authorization code flow and requested scopes. Ensure the
   rule matches the test users and the app can refresh. The Integrator Free
   Plan's `default` server may need its first access policy, and production
   custom authorization servers require API Access Management.
   [Authorization servers](https://developer.okta.com/docs/concepts/auth-servers/),
   [refresh tokens](https://developer.okta.com/docs/guides/refresh-tokens/main/).
3. Copy the server's exact issuer, such as
   `https://example-org.okta.com/oauth2/default`. An issuer with only the
   Okta org hostname identifies the org authorization server, whose access
   tokens are intended for Okta APIs.
4. For an optional ACL, create and assign a group such as `orders-reader`.
   On the custom server's **Claims** tab, add a `groups` claim for the ID
   token and another for the access token. Use **Groups** as the value type
   with a narrow filter such as **Matches regex** `^orders-reader$`. Include
   the ID token claim **Always** for browser ACLs and include the access
   token claim for the applicable API scopes.
   [Add a groups claim](https://developer.okta.com/docs/guides/customize-tokens-groups-claim/).

## Configure the gateway

### decK

Save as `oidc-okta.yaml` and apply it with `oidc-routes.yaml`.

```yaml
_format_version: "3.0"
plugins:
  - name: kyorux-oidc
    route: oidc-example-portal
    config:
      provider: okta
      issuer: https://example-org.okta.com/oauth2/default
      auth_methods: [session, authorization_code]
      client_id: example-okta-web-client
      client_auth_method: client_secret_basic
      client_secret: "{vault://env/okta-client-secret}"
      redirect_uri: https://portal.example.com/callback
      scopes: [openid, profile, offline_access, orders.read]
      session_secret: "{vault://env/oidc-session-secret}"
      logout_path: /logout
      post_logout_redirect_uri: https://portal.example.com/signed-out
  - name: kyorux-oidc
    route: oidc-example-api
    config:
      provider: okta
      issuer: https://example-org.okta.com/oauth2/default
      auth_methods: [bearer]
      audiences: [api://orders]
      required_scopes: [orders.read]
```

### Admin API with curl

After creating the shared Routes, run these requests with the `oidc_admin`
curl helper from the shared setup.

```bash
oidc_admin "$ADMIN_URL/routes/oidc-example-portal/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "okta",
    "issuer": "https://example-org.okta.com/oauth2/default",
    "auth_methods": ["session", "authorization_code"],
    "client_id": "example-okta-web-client",
    "client_auth_method": "client_secret_basic",
    "client_secret": "{vault://env/okta-client-secret}",
    "redirect_uri": "https://portal.example.com/callback",
    "scopes": ["openid", "profile", "offline_access", "orders.read"],
    "session_secret": "{vault://env/oidc-session-secret}",
    "logout_path": "/logout",
    "post_logout_redirect_uri": "https://portal.example.com/signed-out"
}}
JSON

oidc_admin "$ADMIN_URL/routes/oidc-example-api/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "okta",
    "issuer": "https://example-org.okta.com/oauth2/default",
    "auth_methods": ["bearer"],
    "audiences": ["api://orders"],
    "required_scopes": ["orders.read"]
}}
JSON
```

### KyUI

Select **Okta**. The browser plugin uses `client_secret_basic`. In the API
plugin, enter the authorization server's audience in `audiences`. Both
plugins inherit the `groups` claim, so leave **Advanced configuration >
groups claim** empty unless you used a different claim name.

For introspection instead of local JWT validation, open the API plugin's
**Advanced configuration > auth methods**, check `introspection` and clear
`bearer`. Under **Configuration**, supply the issuing client's client ID,
`client_secret_basic` and the matching client secret reference, and keep the
API audience and scope. The **Use** field shows **Custom methods (see Advanced
configuration)**. In decK or the Admin API, make the same changes with
`auth_methods: [introspection]`, `client_id`, `client_auth_method` and
`client_secret`. Use the endpoint from the custom server's discovery.
[Okta OAuth endpoints](https://developer.okta.com/docs/api/openapi/okta-oauth/oauth/customas/).

## Verify and troubleshoot

- Use the shared browser and API checks with a user authorization code
  grant for `orders.read` on the same custom server. On a 401, check the
  issuer and audience. If Okta rejects the authorization before the
  callback, check app assignments and the server's access policy and rule.
- Keep the session active across access-token expiry to check refresh.
  If no refresh token is issued, check the app's Refresh Token grant and
  `offline_access` in the authorization request. If the logout stays at
  Okta, check the exact registered sign-out URI and the discovered
  end-session endpoint.
- Live checks covered group ACLs, Redis-backed refresh, provider logout
  and introspection before and after revocation. If testing revocation
  with introspection, account for the active-result cache
  (`introspection_cache_ttl`, 60 seconds by default). The test tenant's
  plan blocked client credentials, so the API checks used a user grant.
