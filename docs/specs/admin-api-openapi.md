# Admin API OpenAPI spec (#113)

Status: approved by the owner on 2026-11-20.

## 1. Problem

The Kyorux website renders the Admin API reference at `/api/` from an OpenAPI file
synced from this repo. Today that file is `kong-admin-api.yml`, Kong's spec at
version 3.4.0: 36 usable operations, no tags, thin schemas, invalid empty
operation lists, Liquid templates and Wasm filter chains. The site cleans it
at build time and shows a "being updated" notice. Users cannot find basic
operations such as listing services or routes.

## 2. Goals

1. A complete reference for the Kyorux 3.9.4 Admin API, published as
   `docs/api/kyorux-admin-api.yaml` (already allowlisted by the web sync and
   preferred over `kong-admin-api.yml`).
2. Kong's part comes from Kong's own maintained spec, unchanged except for
   what Kyorux removes and the base's own errors, which the overlay fixes
   explicitly (6.2 step 2); Kyorux's part is kept separately and reviewed on
   its own.
3. CI guarantees the published spec is valid, up to date with its inputs, and
   never documents a path Kyorux does not serve.

## 3. Non-goals

- The Admin API authentication **user guide** (#114). The spec describes the
  API contract; the guide explains how to operate it.
- Documenting plugin-provided endpoints that Kong's spec leaves out (for
  example `/key-auths`, `/acls`, `/oauth2_tokens`). They are reported by the
  endpoint check (section 6.4) and can be added to the overlay later.
- Changing Kong's wording or examples beyond what Kyorux needs.

## 4. Approach (decided 2026-11-20)

| Option | Trade-off | Decision |
|---|---|---|
| **Kong base + Kyorux overlay + build script** | Reuses Kong's 142 documented operations; Kyorux changes stay in one small reviewed file; upstream updates are a base refresh plus a rebuild | **Chosen** |
| Copy Kong's spec and hand-edit it | Fastest today, but Kyorux edits mix with Kong's text and every refresh redoes them | Rejected |
| Generate from the Lua routes and schemas | Most faithful to code, much more work, worse descriptions than Kong's | Rejected |

## 5. Source

- Repository: `Kong/developer.konghq.com` (MIT; the spec's own `info.license`
  is Apache 2.0), file `api-specs/gateway/admin-oss/3.9/openapi.yaml`.
- Content: OpenAPI 3.0.0, `info.version` 3.9.0, 64 paths, 142 operations, all
  with a summary, 20 tags, 16 component schemas.
- Kong 3.9.1 to 3.9.4 are patch releases; the endpoint check (6.4) proves
  the paths still match what Kyorux 3.9.4 serves.

## 6. Design

### 6.1 Files

| Path | What | Edited by |
|---|---|---|
| `docs/api/upstream/kong-admin-oss-3.9.yaml` | Kong's file, byte for byte | refresh script only |
| `docs/api/upstream/SOURCE.md` | Source repo, commit SHA, path, licenses, refresh command | refresh script |
| `docs/api/kyorux-overlay.yaml` | Everything Kyorux adds or changes | humans |
| `tools/api/build_spec.py` | Builds the published spec from base + overlay; `--check` mode | humans |
| `tools/api/check_endpoints.py` | Compares spec paths with a running Kyorux's `GET /endpoints` | humans |
| `docs/api/kyorux-admin-api.yaml` | **Generated** and committed (the web sync copies it) | build script only |

`kong-admin-api.yml` (Kong's old 3.4 file in the source tree) stays untouched
to keep the upstream diff small; the web prefers the new file.

### 6.2 Build steps (`build_spec.py`)

1. Load the base.
2. **Fix and remove**, all listed in the overlay so every deviation from
   Kong's file is reviewable *(design review calls)*:
   - `path_fixes:` renames broken base paths, e.g.
     `/services/{service_id_or_name}plugins` -> `/services/{service_id_or_name}/plugins`
     (the per-service plugins operation, too important to drop).
   - Removal of what Kyorux does not ship: paths and tags matching
     `filter-chains|filter_chains|filter_chain|wasm|/schemas/filters`
     (case-insensitive; catches `DELETE /routes/{route_id_or_name}/{filter_chain_id}`
     and `/schemas/filters/{filter_name}`), plus any operation or schema
     property listed under `remove:`.
   - Base artifacts that are not real routes (e.g. `HEAD /{endpoint}`) are
     checked against `/endpoints` and either kept, fixed or removed with a
     comment in the overlay.
3. **Enterprise mentions:** the base has about 19 mentions of Enterprise,
   Konnect, RBAC or workspaces. Each one is reviewed once; the overlay either
   rewrites that description (`descriptions:` by JSON pointer) or keeps it
   when it is accurate for OSS (for example "this field only works in
   Enterprise", which is true for Kyorux too). The build fails if a new
   mention appears that the overlay does not list as reviewed
   (`reviewed_mentions:`), so a base refresh cannot slip one in silently.
4. **info**: title `Kyorux Admin API`, version `3.9.4` (fixed in the
   overlay, no build or release suffix, so the generated file is
   reproducible and `--check` stays stable; the API contract does not change
   between Kyorux builds of 3.9.4) *(design review call)*, a description that says what Kyorux
   is, that the reference derives from Kong's spec, and the attribution;
   `license` Apache 2.0; `x-source` with repo, path and commit of the base.
5. **Security** (auth is opt-in, `kyorux_admin_auth = off` by default):
   - `components.securitySchemes`: `KongAdminToken` (apiKey, header
     `Kong-Admin-Token`) and `BearerToken` (http, scheme `bearer`).
   - Top-level `security: [{}, {KongAdminToken: []}, {BearerToken: []}]`
     (the empty entry means "no auth when disabled").
   - Every operation gets `401` (`$ref` to a shared response: body
     `{"message":"Unauthorized"}`, header `WWW-Authenticate: Bearer realm="kong-admin"`).
   - Every non-`GET`/`HEAD` operation gets `403` (`{"message":"Forbidden"}`,
     "read-only token").
   - `GET /config` gets `403` for `ro` tokens (declarative export cannot be
     redacted). Same for proxy-cache routes if present.
   - Responses already defined by Kong for these codes are kept, not replaced.
6. **Roles and redaction**: an `info.description` section and a
   `x-kyorux-read-only-redaction` note on operations that return credentials
   or plugin configs: for `ro` tokens, secret fields are returned as
   `"<redacted>"` (field list from `docs/specs/admin-api-auth.md` 5.4).
7. **`kyorux_*` options** that change API behavior (credential encryption
   `hash` mode: the `key` field is not readable back) go in the relevant
   descriptions via the overlay.
8. Write `docs/api/kyorux-admin-api.yaml` with stable key order, so rebuilds
   produce no diff.

`--check` rebuilds in memory and fails if the committed file differs.

### 6.3 Format

The output stays **OpenAPI 3.0** like the base (it uses `nullable`, which 3.1
dropped; converting is risk without benefit for the site). This changes issue
#113's "validates as OpenAPI 3.1" to "validates as OpenAPI 3.0".

### 6.4 Endpoint check (`check_endpoints.py`)

- Input: the built spec and the JSON of `GET /endpoints` from a running
  Kyorux (Kong lists every registered Admin API route there, including
  bundled plugin routes).
- Path templates are normalized (`{services}`, `:services`, `{id}` all become
  `{}`) before comparing.
- **Fails** if the spec documents a path Kyorux does not serve, except paths
  listed in the overlay under `expected_unserved:` with a reason. First
  entry: `/debug/cluster/control-planes-nodes/log-level/{log_level}`, which
  Kong only registers with `role = control_plane`, while the smoke test runs
  a traditional DB-less node *(design review call)*.
- **Reports** (does not fail) served paths missing from the spec, so gaps
  are visible.
- Runs in CI from `kyorux/test/smoke.sh`, which already starts the built
  image; the script receives the `/endpoints` JSON fetched through the
  existing helper container.

### 6.5 CI

*(Design review call.)* `image.yml` and `specs.yml` ignore `docs/**`, so
spec-only PRs would never run checks there, and dropping that filter would
trigger a multi-hour Bazel build for text changes. Instead:

- **New lightweight workflow** `.github/workflows/api-spec.yml`, on pull
  requests and pushes touching `docs/api/**`, `tools/api/**` or
  `kong/api/**`: `python3 tools/api/build_spec.py --check` and
  `openapi-spec-validator docs/api/kyorux-admin-api.yaml` (pinned). Minutes,
  no Bazel.
- **Endpoint check** stays in `kyorux/test/smoke.sh`, so it runs in both
  image jobs (`image` and the self-hosted `pr-image`) whenever code changes,
  which is when served paths can change. A spec-only PR cannot change what
  Kyorux serves, only what it documents; a path added to the overlay that
  does not exist is caught on the next image build. Accepted gap.

Python, like the other repo tools (`tools/brand`). Dependencies: `PyYAML`
and `openapi-spec-validator`, pinned, installed in the CI step.

### 6.6 Refresh

`tools/api/build_spec.py --refresh <commit>` downloads the base from
`Kong/developer.konghq.com` at that commit, rewrites `SOURCE.md`, and
rebuilds. A refresh is its own PR, so the diff of Kong's changes is visible.

## 7. Effect on the website

After merge, the sync workflow opens a PR in the website repository with the new file.
The web build then uses it, the "being updated" notice disappears (it is only
added for the old file), and the sidebar uses Kong's tags. `cleanSpec` keeps
running; on this input it removes nothing. Shrinking it is a later cleanup.

## 8. Left to the implementer

- JSON pointer syntax details in the overlay.
- Exact wording of the auth and redaction descriptions (from
  `docs/specs/admin-api-auth.md`).
- Which bundled plugin endpoints to add to the overlay now, if any.
