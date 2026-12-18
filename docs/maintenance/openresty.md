# Maintaining OpenResty and the nginx patches

Kyorux is Kong Gateway 3.9.4, but its OpenResty is **not** Kong's. Since #140
Kyorux follows upstream OpenResty and nginx. Kong 3.9 stays on OpenResty
1.25.3 and Kong `master` on 1.27.1.

## Why

Kong 3.9 ships nginx 1.25.3 (2023). Every nginx security fix has to be
backported by hand to code that upstream no longer maintains. Kong itself
lags here: CVE-2026-1642 (fixed by nginx in February 2026) is not patched in
Kong 3.9.x or Kong `master` in November 2026. Tracking Kong's patch set means
inheriting that delay.

On a current OpenResty most advisories are already fixed in the release.
The rest are fixed by nginx first, and their official commits apply to a
recent nginx as they are, with no backporting.

## Policy

- **Base:** the latest OpenResty release (`OPENRESTY` in `.requirements`).
- **Between releases:** nginx security fixes are applied as the **official
  nginx commits** (github.com/nginx/nginx), one patch file per commit, in the
  `nginx-<version>_NN-CVE-...` slots (11 and up).
- **New OpenResty release:** upgrade within weeks, not years. Patches that the
  release already contains are dropped.
- **Kong's functional patches** (slots 01-10, ngx_lua, stream, LuaJIT, cjson)
  are ported by us. Watch Kong `master` and `release/3.9.x` for changes to
  `build/openresty/patches` and port the ones that matter.
- **Only modules we build count.** HTTP/3 and mail are not compiled; their
  advisories are recorded as not applicable in `CHANGELOG-KYORUX.md`.

## Patch set

Bazel applies every file in `build/openresty/patches` in **sorted name
order** (`LC_ALL=C`), with `patch -p1` from the OpenResty root. Numbers fix
the order; files must apply with no offset or fuzz.

| Files | What | Origin |
|---|---|---|
| `LuaJIT-*_01..03` | version macro, CC env, no build path baked into the binary | Kong |
| `lua-cjson-*_01` | error on `\0` in the middle of JSON input | Kong |
| `nginx-*_01..07` | upstream client certs and TLS verify (http, stream), no server tokens, gRPC `:authority`, dynamic log level, cross build | Kong |
| `nginx-*_08` | no upstream `keepalive` cache unless configured (nginx 1.29.7 turned it on by default) | Kyorux |
| `nginx-*_11..` | security fixes, official nginx commits; the first line names the CVE and the commit | nginx |
| `ngx_lua-*_01..02` | dynamic log level, `ngx.log` with light userdata | Kong |
| `ngx_lua-*_03` | `kong.client.tls.disable_http2_alpn()` (PDK, `client_hello` phase only). Kong `master` dropped it; in Kong 3.9.4 OSS no core code calls it, but it is public PDK API, so we keep it (`94-kyorux_disable_http2_alpn_spec.lua`) | Kong 3.9 |
| `ngx_lua-*_04` | the keepalive pool name passed to `ngx.balancer.set_current_peer` is never used as the upstream TLS name (SNI, certificate hostname); `proxy_ssl_name` / `grpc_ssl_name` decide, as in Kong 3.9 | Kyorux |
| `ngx_lua-*_05` | "upstream keepalive cache full" warning: 60 or more evictions in a 60-second window, at most once per minute per worker, logged without request context | Kyorux |
| `ngx_lua-*_06` | preserve Kong 3.9's zero idle timeout by omitting the idle timer | Kyorux |
| `ngx_lua-*_07` | retain one copy of a long pool key per connection across cache hits | Kyorux |
| `ngx_stream_lua-*_01` | expose the request struct to lua-kong-nginx-module | Kong |
| `openresty_01` | custom prefix and CC for the Bazel build | Kong |

Upstream keepalive uses ngx_lua's native `balancer_keepalive` (see
`kong/init.lua`, `Kong.balancer`): one cache per worker shared by every
pool, sized by `kyorux_upstream_keepalive_max_idle` (rendered as
`balancer_keepalive`); `upstream_keepalive_pool_size` is only an input to its
`auto` value, not a size per pool. Kong 3.9's dynamic keepalive patches are
gone. nginx's own upstream `keepalive` cache must stay off: it matches
connections by address only and would share TLS connections between
services with different SNI, CA or client certificate. `nginx-*_08` keeps it
off by default, and `25-upstream_keepalive_spec.lua` (in CI) checks it on
the upstream side.

## Read nginx's "Change:" entries

Each upgrade, read every `*) Change:` entry in https://nginx.org/en/CHANGES
between the old and the new version, not only the security ones. A default
that changes under Kong's template is the most likely way to break
behavior silently: the upstream `keepalive` default of 1.29.7 passed every
patch check and the build, and was only caught by measuring connections.

## Recipes

### A new nginx security advisory

1. Read the entry in https://nginx.org/en/CHANGES and find the commits in
   `release-<prev>...release-<new>` on github.com/nginx/nginx.
2. Download each commit as a patch (`https://github.com/nginx/nginx/commit/<sha>.patch`),
   rewrite paths to `bundle/nginx-<version>/` and save it as
   `nginx-<version>_NN-CVE-YYYY-NNNNN.patch` with a first line
   `Kyorux: CVE-... Backport of nginx <sha> (nginx <release>): <subject>`.
   Some fixes are several commits: keep upstream's order in the numbering.
3. `kyorux/dev/openresty-patches.sh apply <openresty-src>` must report a
   clean apply.
4. Changelog entry under Security, CI green, PR.

### A new OpenResty release

1. Download the tarball and its `.asc`. Verify the signature: OpenResty
   releases are signed by Yichun Zhang (agentzh), key
   `25451EB088460026195BD62CB550E09EA0E98066`. Write the SHA256 of the
   verified tarball to `OPENRESTY_SHA256`.
2. `kyorux/dev/openresty-patches.sh check <new-src>`:
   `INCLUDED` patches are dropped, `DRIFT` ones are regenerated, `CONFLICT`
   ones are ported by hand (read upstream's version of the fix first: often
   it is there with a different shape).
3. Regenerate the set against the new tree so every file applies with no
   offset or fuzz (`apply` must pass). Rename the version in file names.
4. Update `kong/meta.lua` (`_DEPENDENCIES.nginx`).
5. Bazel caches `.requirements` and the patch list:
   `bazel sync --only=kong_bindings` before building.
6. Run the broad spec list (`kyorux/dev/openresty-specs.txt`) on the branch
   and on `main` and compare the `not ok` lines; run `kyorux/perf`.
7. Check the release notes of OpenResty, ngx_lua and lua-resty-core for API
   changes Kong's Lua code depends on (balancer, ssl, headers, logging).
