# Security

## Reporting a vulnerability

**Please do not open a public issue, pull request or discussion for a
vulnerability.** Report it privately, by either of these:

- [GitHub private vulnerability reporting](../../security/advisories/new)
  (preferred: it keeps the report, our discussion and the fix in one private
  place);
- e-mail to **security@kyorux.com**.

Please include the Kyorux version or image digest, the configuration needed to
reproduce the issue, its impact as you understand it, and a proof of concept if
you have one.

### What happens next

| Step | Target |
|---|---|
| Acknowledgement of your report | 3 business days |
| First assessment (confirmed or not, severity) | 7 days |
| Fix released | See [patching targets](#patching-targets) below |

We fix the issue in a private security advisory, publish the advisory and the
fixed release at the same time, and credit you unless you prefer otherwise.
We ask you to keep the details private until then, and in any case for no more
than 90 days from your report. If the issue is being actively exploited, we
publish sooner.

### Scope

- **Kyorux-specific code and configuration** (`kong/kyorux/`, `kyorux/`, our
  patches and defaults, the container image): report it here.
- **Kong code we inherit unchanged** also affects Kong Gateway: report it here
  and we coordinate with Kong, or report it to Kong directly (see
  [docs/upstream/SECURITY.kong.md](docs/upstream/SECURITY.kong.md)).
- **Third-party components** (nginx, OpenSSL, OpenResty, PCRE2, libexpat...):
  report them to their projects; we pick up their fixes (see below).

We do not take legal action against good-faith research that respects this
policy, avoids harm to users and data, and does not test against systems you
do not own.

## Supported versions

| Version | Base | Supported |
|---|---|---|
| `main` and the latest release | Kong OSS 3.9.4 built from source | Yes |

Kong only publishes OSS up to the 3.9.x branch. Kyorux maintains that branch: it
follows upstream fixes (Kong's `release/3.9.x` and `master`) and applies the
ones Kong does not ship for OSS.

## How it is kept up to date

- **Daily monitoring** of the components Kyorux ships against the nginx and
  OpenSSL advisories, NVD, Kong's security advisories and new upstream patch
  releases. Findings are prioritised with CISA's Known Exploited
  Vulnerabilities catalog and FIRST's EPSS, and triaged privately.
- **Native dependencies** pinned in `.requirements` (OpenSSL, OpenResty, PCRE2,
  libexpat...) and built from source: updated when security fixes are released,
  without waiting for Kong.
- **Nginx/OpenResty patches** in `build/openresty/patches/`, including fixes
  Kong has not shipped for OSS.
- **Backports** of fixes from Kong `master` with `git cherry-pick -x`.
- **Lua dependencies** of the rockspec reviewed against luarocks.org.
- **Image:** rebuilt weekly for base-image fixes, scanned with Trivy, shipped
  with an SPDX SBOM.

Every security change is listed in [CHANGELOG-KYORUX.md](CHANGELOG-KYORUX.md).

## Patching targets

| Severity (affecting Kyorux as built) | Fix released, once an upstream fix exists |
|---|---|
| CRITICAL, or actively exploited | 72 h |
| HIGH | 7 days |
| MEDIUM | next release |
| LOW | next release, as convenient |

Vulnerabilities in code Kyorux does not compile (for example nginx HTTP/3 or
mail modules) or does not use are recorded as not affected.

## Sources we follow

- [Kong security advisories](https://github.com/Kong/kong/security/advisories)
  and `fix(...)` commits on Kong `master`
- [nginx](https://nginx.org/en/security_advisories.html),
  [OpenSSL](https://openssl-library.org/news/vulnerabilities/) and
  [OpenResty](https://openresty.org/en/ann.html)
- [NVD](https://nvd.nist.gov/), [OSV.dev](https://osv.dev/), the
  [GitHub Advisory Database](https://github.com/advisories),
  [CISA KEV](https://www.cisa.gov/known-exploited-vulnerabilities-catalog) and
  [EPSS](https://www.first.org/epss/)
- Changelogs of the rockspec Lua dependencies

## Known limitations

- Image scanners (Trivy) do not detect the libraries Kong builds into
  `/usr/local` (OpenSSL, OpenResty). This will be covered by an SBOM of the
  embedded components (planned). Until then, their versions are in
  `.requirements` and are monitored daily (see above).

Kong's original security policy is in
[docs/upstream/SECURITY.kong.md](docs/upstream/SECURITY.kong.md).
