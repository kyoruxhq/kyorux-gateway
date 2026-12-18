# Dependency policy

Kyorux is a drop-in replacement for Kong Gateway 3.9, so every library change
is weighed against the users who move from Kong: their config, their custom
plugins and serverless functions, and clusters where Kong and Kyorux nodes run
side by side during a migration.

## Scope and documentation audience

Apply the review below to shipped/runtime dependencies and build/test/CI tools,
but identify which kind is changing. Runtime libraries, release-image contents,
packaging and compilers can affect customers or the produced artifact; assess
that effect even if the changed file is in CI. Test-only helper images and
workflow tools with no product impact need their rationale, relevant behavior
changes and validation in the PR and owning runbook. They do not require a
customer compatibility row or release note merely because their version changed.
See [documentation scope](documentation.md) for destinations and examples.

## Rule: priorities, in this order

A dependency is added or bumped only when it improves one of these, and a gain
higher on the list can justify a cost lower on it:

1. **Security**: a published advisory, or a fix we can show matters to Kyorux.
   A change that weakens security (for example, sending client data to third
   parties) counts against it.
2. **Reliability** (service availability): fixes that keep traffic flowing,
   health checks working, certificates renewing, no hangs or leaks.
3. **Functionality**: features or fixes users need (a storage backend that
   works, FIPS mode).
4. **Backward compatibility** with Kong 3.9: config, Lua APIs, wire formats
   (cookies, tokens, headers), behavior custom code relies on.

Two readings of the list:

- **A compatibility break that can drop real traffic is a reliability issue**
  (2), not only a compatibility one (4). For a drop-in replacement, a custom
  plugin that fails in production after migrating is an outage for that user.
- **An unmaintained version is a security risk** (1), even without a known
  CVE: when one appears there is no fix to take and it must be backported by
  hand (as with nginx 1.25.3 before #141). End-of-life or abandoned releases
  are a reason to move.

"Newer" with no gain in 1-3 is not a reason: the library stays at Kong 3.9's
version. When a change costs backward compatibility, the PR documents it in
`CHANGELOG-KYORUX.md` and, if users must act, in the migration guide.

## Review for every addition or bump

Before a PR adds or bumps a dependency (here, in OpenResty/nginx, or in a
base image):

1. Read the changelog **and the commit diff** between the two versions. Many
   projects do not list every change (luasocket 3.0-rc1 -> 3.1.0 covered nine
   years of commits under "read the diff yourself").
2. Look for behavior changes, not only CVEs: defaults, new errors on input that
   used to work, headers added or removed, protocol versions, cookie, token or
   crypto formats, timeouts, logging.
3. Score each change against the four priorities above.
4. Put a short table in the PR: version range, change, effect on each
   priority, decision.
5. When a compatibility risk is plausible but unclear, check it (read the
   code path, or run the Kong specs that use the library on the branch and on
   `main`; see `kyorux/dev/README.md`) instead of guessing either way.

## Example: the Lua dependencies of #25, reviewed in #145

| Library | Change | Effect | Decision |
|---|---|---|---|
| lua-resty-openssl 1.5.1 -> 1.6.4 | EC/JWK fixes, nginx >= 1.27 support | security + needed by OpenResty 1.31; no visible change | kept |
| lua-resty-healthcheck 3.1.0 -> 3.1.2 | active probes over HTTP/1.1, falls back on 505/426 | reliability: probes to HTTP/1.1-only upstreams silently did nothing; compatible negotiation | kept |
| lua-resty-acme 0.15.0 -> 0.16.0 | processing-state detection fix, atomic Redis set | reliability of certificate issuance; no visible change | kept |
| lua-resty-session 4.0.5 -> 4.1.5 | Redis cluster auth, FIPS, storage TTL; optional session binding | functionality; cookie MAC and key derivation unchanged without binding flags (Kong 3.9 sets none), so cookies interoperate | kept |
| lua-resty-http 0.17.2 -> 0.18.0 | POST/PUT/PATCH without a body fail; client `traceparent` copied to outgoing requests | security cost (trace id to third parties) and breaks custom plugins | reverted |
| luasocket 3.0-rc1 -> 3.1.0 | `socket.tcp()` creates the descriptor lazily | `setoption()` before `bind()` fails; hung Kong's test helpers; no gain | reverted |
| penlight 1.14 -> 1.15, lyaml 6.2.8 -> 6.2.10 | Lua 5.5 support, docs | no gain in 1-3 | reverted |

The OpenResty 1.25.3 -> 1.31.8 upgrade (#141) is the large example: justified
by security (dozens of hand-backported nginx CVEs), with every nginx default
change reviewed and the one that hurt (upstream keepalive on by default)
neutralized by a patch.

## KyUI

KyUI replaces nothing in Kong, so backward compatibility there means KyUI's
own earlier releases (its database, its configuration), not Kong. The same
priorities and the same review apply to its npm packages and images.
