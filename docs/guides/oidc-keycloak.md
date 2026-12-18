# Configure Keycloak for kyorux-oidc

Use a Keycloak realm to issue ID tokens for the website and access tokens
for the API. Follow the [shared gateway setup](https://kyorux.com/docs/guides/oidc/#shared-setup-for-provider-examples)
for Routes, application commands, KyUI and smoke tests.

## Set up Keycloak

1. Create a realm named `orders`. Use the realm's public issuer, for example
   `https://sso.example.com/realms/orders`. Verify it against the realm's
   discovery document. Behind a reverse proxy, configure Keycloak's public
   hostname so discovery advertises HTTPS endpoints that the gateway can
   reach.
   [OIDC endpoints](https://www.keycloak.org/securing-apps/oidc-layers),
   [hostname configuration](https://www.keycloak.org/server/hostname).
2. In **Clients**, create an OpenID Connect client `orders-portal`. Turn on
   **Client authentication** and **Standard flow**. Use **Client Id and
   Secret** in **Credentials** and store the secret as
   `KEYCLOAK_CLIENT_SECRET`. Set **Valid redirect URIs** to
   `https://portal.example.com/callback` and **Valid post logout redirect
   URIs** to `https://portal.example.com/signed-out`. In the client's
   advanced settings, select `S256` for **Proof Key for Code Exchange Code
   Challenge Method**.
   [Keycloak client settings](https://www.keycloak.org/docs/latest/server_admin/#_oidc_clients).
3. Create an OIDC client named `orders-api` to represent the resource.
   Under **Client scopes**, create `orders:read` with **Include in token
   scope** on. Add an **Audience** mapper to that scope and select
   `orders-api` as **Included Client Audience**. Include it in the access
   token and leave it off the ID token. Link `orders:read` as an **Optional**
   scope on `orders-portal` and any other permitted client that obtains API
   tokens. Those clients request `orders:read` explicitly. You can restrict
   who receives the scope through Keycloak role scope mappings.
   [Keycloak audience support](https://www.keycloak.org/docs/latest/server_admin/#audience-support),
   [client scopes](https://www.keycloak.org/docs/latest/server_admin/#_client_scopes).
4. For an optional ACL, create a group `orders-reader` and add a user.
   In the issuing client's dedicated client scope, add a **Group
   Membership** mapper with token claim name `groups`. Turn off **Full
   group path** for values such as `orders-reader`, and enable the ID
   and access token outputs. For ACLs with introspection, include the claim
   in token introspection too.
   [Protocol mappers](https://www.keycloak.org/docs/latest/server_admin/#_protocol-mappers).

## Configure the gateway

### decK

Save as `oidc-keycloak.yaml` and apply it with `oidc-routes.yaml`.

```yaml
_format_version: "3.0"
plugins:
  - name: kyorux-oidc
    route: oidc-example-portal
    config:
      provider: keycloak
      issuer: https://sso.example.com/realms/orders
      auth_methods: [session, authorization_code]
      client_id: orders-portal
      client_auth_method: client_secret_basic
      client_secret: "{vault://env/keycloak-client-secret}"
      redirect_uri: https://portal.example.com/callback
      scopes: [openid, profile, orders:read]
      session_secret: "{vault://env/oidc-session-secret}"
      logout_path: /logout
      post_logout_redirect_uri: https://portal.example.com/signed-out
  - name: kyorux-oidc
    route: oidc-example-api
    config:
      provider: keycloak
      issuer: https://sso.example.com/realms/orders
      auth_methods: [bearer]
      audiences: [orders-api]
      required_scopes: [orders:read]
```

### Admin API with curl

After creating the shared Routes, run these requests with the `oidc_admin`
curl helper from the shared setup.

```bash
oidc_admin "$ADMIN_URL/routes/oidc-example-portal/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "keycloak",
    "issuer": "https://sso.example.com/realms/orders",
    "auth_methods": ["session", "authorization_code"],
    "client_id": "orders-portal",
    "client_auth_method": "client_secret_basic",
    "client_secret": "{vault://env/keycloak-client-secret}",
    "redirect_uri": "https://portal.example.com/callback",
    "scopes": ["openid", "profile", "orders:read"],
    "session_secret": "{vault://env/oidc-session-secret}",
    "logout_path": "/logout",
    "post_logout_redirect_uri": "https://portal.example.com/signed-out"
}}
JSON

oidc_admin "$ADMIN_URL/routes/oidc-example-api/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "keycloak",
    "issuer": "https://sso.example.com/realms/orders",
    "auth_methods": ["bearer"],
    "audiences": ["orders-api"],
    "required_scopes": ["orders:read"]
}}
JSON
```

### KyUI

Select **Keycloak**. The browser plugin uses `client_secret_basic`. Both
plugins inherit the `groups` claim, so leave **Advanced configuration >
groups claim** empty unless you used a different token claim.

For introspection instead of local JWT validation, create a confidential
Keycloak client, for example `orders-introspector`. Add it as an additional
access-token audience using an Audience mapper. Include the audience
mappers in introspection responses and keep `orders-api` in the token's
audience. On the API plugin, open **Advanced configuration > auth methods**,
check `introspection` and clear `bearer`. Enter the introspecting client ID,
`client_secret_basic` and its secret reference in **Configuration**. Keep
the API audience and scope. In decK or the Admin API, configure
`auth_methods: [introspection]`, `client_id`, `client_auth_method` and
`client_secret`. Leave `introspection_endpoint` unset to use discovery.
[Keycloak introspection endpoint](https://www.keycloak.org/securing-apps/oidc-layers#_token_introspection_endpoint).

## Verify and troubleshoot

- Run the shared browser and API checks. Use a user code grant that requests
  `orders:read`, or use a separate confidential client with **Service
  accounts roles** enabled and the scope linked for a client credentials
  grant. A service account does not inherit the browser user's group ACL.
- If an access token gets 401, use **Client scopes > Evaluate** for the
  issuing client to check that `aud` contains `orders-api`. For a 403,
  confirm that the optional scope was requested and included. If
  introspection says the token is inactive, check that its audience also
  contains the introspecting client.
- Standard code flow supplies a refresh token for the online session.
  Check refresh across access-token expiry within the realm and client
  session lifetimes. If the logout redirects to Keycloak but stops there,
  check the registered post-logout URI. Live checks covered browser ACLs,
  Redis-backed refresh, provider logout and introspection after revocation.
