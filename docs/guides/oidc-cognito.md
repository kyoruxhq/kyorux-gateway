# Configure Amazon Cognito for kyorux-oidc

Use a Cognito user pool with a domain for managed login and OAuth endpoints.
Follow the [shared gateway setup](https://kyorux.com/docs/guides/oidc/#shared-setup-for-provider-examples)
for Routes, application commands, KyUI and smoke tests.

## Set up Amazon Cognito

1. Create a user pool in the intended region. Configure a managed login
   domain such as `https://example-orders.auth.eu-west-1.amazoncognito.com`.
   Copy the user-pool issuer from discovery. For an original issuer it
   looks like `https://cognito-idp.eu-west-1.amazonaws.com/eu-west-1_Example123`.
   For an updated issuer, the hostname is
   `issuer-cognito-idp.eu-west-1.amazonaws.com`. Use the issuer for discovery
   and token validation, and the managed login domain for the OAuth
   endpoints that discovery advertises.
   [Cognito issuer and endpoints](https://docs.aws.amazon.com/cognito/latest/developerguide/federation-endpoints.html).
2. In the pool's **App clients**, create a confidential web app client with
   a client secret. Configure managed login with the Cognito user pool
   identity provider and the **Authorization code grant**. Register
   `https://portal.example.com/callback` under **Allowed callback URLs**
   and `https://portal.example.com/signed-out` under **Allowed sign-out
   URLs**. Allow the `openid` and `profile` scopes. Enable token
   revocation for the logout example below. Copy the client ID and store
   the secret as `COGNITO_CLIENT_SECRET`.
   [App client settings](https://docs.aws.amazon.com/cognito/latest/developerguide/user-pool-settings-client-apps.html),
   [Cognito PKCE](https://docs.aws.amazon.com/cognito/latest/developerguide/using-pkce-in-authorization-code.html).
3. In the user pool's **Resource servers**, create a resource server with
   identifier `orders` and scope `read`. Allow `orders/read` on the app
   client, and request it along with `openid profile` in the code flow.
   Code grants yield a refresh token without requesting `offline_access`.
   For unbound access tokens, the preset compares `client_id` to
   `audiences`. Use the permitted app client ID and require the API's
   custom scope so an access token minted for that client without the
   scope cannot call the route.
   [Custom scopes and resource servers](https://docs.aws.amazon.com/cognito/latest/developerguide/cognito-user-pools-define-resource-servers.html),
   [token endpoint](https://docs.aws.amazon.com/cognito/latest/developerguide/token-endpoint.html).
4. For an optional ACL, create a pool group `orders-reader` and add a user.
   Cognito emits the group name in `cognito:groups` in both token types,
   and the preset reads that claim. An IAM role is unnecessary for this
   gateway ACL.
   [Cognito groups](https://docs.aws.amazon.com/cognito/latest/developerguide/cognito-user-pools-user-groups.html).

## Configure the gateway

### decK

Save as `oidc-cognito.yaml` and apply it with `oidc-routes.yaml`.

```yaml
_format_version: "3.0"
plugins:
  - name: kyorux-oidc
    route: oidc-example-portal
    config:
      provider: cognito
      issuer: https://cognito-idp.eu-west-1.amazonaws.com/eu-west-1_Example123
      auth_methods: [session, authorization_code]
      client_id: examplecognitoappclient
      client_auth_method: client_secret_basic
      client_secret: "{vault://env/cognito-client-secret}"
      redirect_uri: https://portal.example.com/callback
      scopes: [openid, profile, orders/read]
      session_secret: "{vault://env/oidc-session-secret}"
      logout_path: /logout
      post_logout_redirect_uri: https://portal.example.com/signed-out
      revoke_tokens_on_logout: true
      revocation_endpoint: https://example-orders.auth.eu-west-1.amazoncognito.com/oauth2/revoke
  - name: kyorux-oidc
    route: oidc-example-api
    config:
      provider: cognito
      issuer: https://cognito-idp.eu-west-1.amazonaws.com/eu-west-1_Example123
      auth_methods: [bearer]
      audiences: [examplecognitoappclient]
      required_scopes: [orders/read]
```

### Admin API with curl

After creating the shared Routes, run these requests with the `oidc_admin`
curl helper from the shared setup.

```bash
oidc_admin "$ADMIN_URL/routes/oidc-example-portal/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "cognito",
    "issuer": "https://cognito-idp.eu-west-1.amazonaws.com/eu-west-1_Example123",
    "auth_methods": ["session", "authorization_code"],
    "client_id": "examplecognitoappclient",
    "client_auth_method": "client_secret_basic",
    "client_secret": "{vault://env/cognito-client-secret}",
    "redirect_uri": "https://portal.example.com/callback",
    "scopes": ["openid", "profile", "orders/read"],
    "session_secret": "{vault://env/oidc-session-secret}",
    "logout_path": "/logout",
    "post_logout_redirect_uri": "https://portal.example.com/signed-out",
    "revoke_tokens_on_logout": true,
    "revocation_endpoint": "https://example-orders.auth.eu-west-1.amazoncognito.com/oauth2/revoke"
}}
JSON

oidc_admin "$ADMIN_URL/routes/oidc-example-api/plugins" <<'JSON'
{"name":"kyorux-oidc","config":{
    "provider": "cognito",
    "issuer": "https://cognito-idp.eu-west-1.amazonaws.com/eu-west-1_Example123",
    "auth_methods": ["bearer"],
    "audiences": ["examplecognitoappclient"],
    "required_scopes": ["orders/read"]
}}
JSON
```

### KyUI

Select **AWS Cognito**. On the browser plugin, set **Advanced
configuration > revoke tokens on logout** and enter the managed login
`/oauth2/revoke` URL in `revocation endpoint` as shown. The preset revokes
only refresh tokens and uses `logout_uri` with `client_id` for managed
logout. It uses the managed login domain's `/logout` if discovery omits
the end-session endpoint. Leave **logout id token hint** on **Use provider
default**.

On the API plugin, enter the app client ID in `audiences` and leave
**Advanced configuration > audience claim** empty for the preset's
`client_id` default. Keep the required custom scope and leave **groups claim**
empty for `cognito:groups`.

For resource-bound user access tokens, use a URL-formatted resource server
identifier such as `https://api.example.com/orders` and have the OAuth client
send that URL as `resource` on the authorization request. If the gateway
starts the request, set `extra_auth_params.resource` using the JSON field in
**Advanced configuration**. On the API plugin, set **audience claim** to
`aud`, **audiences** to the URL and **required scopes** to the full custom
scope, for example `https://api.example.com/orders/read`. Allow that same
scope on the app client and request it in the code flow. Resource binding
applies to user grants and was outside the live Cognito run.
[AWS resource binding](https://docs.aws.amazon.com/cognito/latest/developerguide/cognito-user-pools-define-resource-servers.html#cognito-user-pools-resource-binding).

## Verify and troubleshoot

- Run the shared browser and API checks. Use an access token from the
  managed login code grant for the app client in `audiences`, with
  `orders/read`. For a 401, check whether you used the login domain as the
  issuer, chose `aud` for an unbound token, or issued the token to a
  different client. For a 403, verify the custom scope was granted.
- Keep the session active across access-token expiry to check refresh.
  If logout fails to land on the public page, check the exact allowed
  sign-out URL and that the request to Cognito carries `logout_uri` and
  `client_id`. Live QA covered group ACLs, Redis-backed refresh, hosted
  logout and direct refresh-token revocation. RFC 7662 introspection is
  unavailable. With local JWT validation, an issued access token can
  continue to work until it expires.
  [Cognito sign-out](https://docs.aws.amazon.com/cognito/latest/developerguide/logout-endpoint.html),
  [token revocation](https://docs.aws.amazon.com/cognito/latest/developerguide/revocation-endpoint.html).
