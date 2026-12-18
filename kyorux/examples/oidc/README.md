# kyorux-oidc example: Kyorux + Keycloak

A local playground for the [kyorux-oidc guide](../../../docs/guides/oidc.md):
Kyorux in DB-less mode, Keycloak 26 with a small realm, and an echo backend.
Not for production: Keycloak runs in dev mode over HTTP and the plugin does
not verify its TLS certificate.

```bash
kyorux/dev/build-image.sh kyorux:local      # or KYORUX_IMAGE=<published image>
cd kyorux/examples/oidc
docker compose up -d
```

Keycloak takes 30-60 s to start. Until it answers, requests that need it get
503 from the plugin.

## API with bearer tokens

```bash
TOKEN=$(curl -s http://localhost:8080/realms/example/protocol/openid-connect/token \
  -d grant_type=client_credentials -d client_id=svc-orders -d client_secret=svc-secret \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')

curl -i http://localhost:8000/api/anything                                # 401
curl -s http://localhost:8000/api/anything -H "Authorization: Bearer $TOKEN" # 200, X-Client: svc-orders
```

## Browser login

Open <http://localhost:8000/app/anything> and log in as `alice` /
`alice-pass`. The echo shows `X-User: alice` and `X-Groups: admins`, and no
session cookie. To log out, send a `POST` to `/app/logout` (for example from
a form on the page); a `GET` is proxied like any other request.

```bash
docker compose down
```
