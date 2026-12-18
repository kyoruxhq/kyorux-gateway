## What and why

<!-- What changes and the reason for it. Link the issue. -->

## Compatibility and plugin impact

<!--
Required. Kyorux keeps Kong 3.9 configurations and plugins working: say what this changes
for configurations, clients and custom plugins / serverless functions (PDK,
Lua libraries, nginx/OpenResty behavior, DAO, Admin API, defaults, wire
formats). Check it, do not assume it. Choose documentation by audience:
see docs/maintenance/documentation.md.

- "None (checked: <how>)", or
- the row added or updated in docs/compatibility.md, and the
  CHANGELOG-KYORUX.md entry for user-visible product changes.

For CI/test/docs-only work with no product impact, explain "None (checked: ...)"
and use the owning maintainer runbook when durable instructions changed. Do not
add CI-only release notes or compatibility rows. Packaging, release-image or
build changes can still affect users; inspect their shipped effect first.
-->

## Dependencies

<!--
Only if a dependency is added or bumped (docs/maintenance/dependencies.md):
identify whether it is shipped/runtime or build/test/CI tooling; include
version range, behavior changes from the changelog AND the diff, effect on
security / reliability / functionality / backward compatibility, decision.
Tooling-only review stays here and in its runbook unless product impact exists.
-->

## Tests

<!--
What actually ran, for which SHA/artifact/environment, and the result/limitations.
Distinguish local/mocked checks, real integration and formal release evidence.
Queued, skipped or old-commit checks are not a current-head pass. Local baseline
comparison helps diagnosis; it does not waive required CI/release checks.
-->
