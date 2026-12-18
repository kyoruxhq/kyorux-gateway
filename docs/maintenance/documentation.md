# Documentation scope and evidence

Use this guide before choosing where to document a change. It applies to every
maintainer and contributor. The audience and observable effect determine the documentation, not the file
extension, the presence of a dependency bump, or the fact that CI changed.

## Choose the audience and owning document

| Change or information | Audience / location | Trigger and boundary |
| --- | --- | --- |
| Shipped Kyorux behavior or supported product contract | Users / [CHANGELOG-KYORUX.md](../../CHANGELOG-KYORUX.md) | Summarize user-visible changes, including changes to distributed packages/images, defaults, installation, upgrades and supported clients. CI-only setup, fixtures and editorial changes do not need entries. Preserve upstream changelogs. |
| Compatibility impact on configurations, clients or plugins | Users and plugin authors / [docs/compatibility.md](../compatibility.md) | Explain the observable difference, who is affected and what to do. Use this for supported product behavior and compatibility constraints, not internal CI operation. |
| Customer action or supported operating procedure | Operators / the relevant [guide](../guides/) | Update installation, configuration, migration or recovery steps when customers must act. Link release notes and compatibility details as applicable. |
| CI, runners, test harness or local developer procedure | Maintainers / the owning README or runbook | For example, the [development guide](../../kyorux/dev/README.md) or [rehearsal harness](../../kyorux/test/upgrade-rehearsal/README.md). Keep durable commands, prerequisites and limitations here. |
| Large-feature design and constraints | Implementers/reviewers / [docs/specs/](../specs/) | Write before implementation as required by project rules. Mark proposed, implemented and verified parts accurately; a spec is not execution evidence. |
| Dependency rationale and risk | Reviewers / PR Dependencies section using [dependency policy](dependencies.md) | Review the relevant changelog/diff, behavior changes and validation. A CI tool version bump alone does not create a customer-facing release note. |
| Decisions, unresolved scope, coordination or checkpoint | Maintainers / the tracked issue or PR | Read later comments as well as the original description. Link the decision in durable documentation when implemented. Add checkpoints as new comments; retain original descriptions and earlier checkpoints unless their author asks to edit them. |
| Exact commands, environment, results, CI runs or artifact identities | Reviewers / PR validation section and the applicable evidence record | Record the SHA/artifact and what actually ran. Retain formal release evidence according to its release procedure. Do not turn one run's result into an unconditional support claim. |

The [public documentation](https://kyorux.com/docs/) builds from
an allowlist of reviewed customer guides, selected README sections,
`CHANGELOG-KYORUX.md` and the Admin API spec. New guides are not published by
default: a maintainer adds a guide to the allowlist after reviewing it for
publication. Keep the listed sources suitable for customers. Keep issue
references, QA evidence and maintainer notes in the destinations above.

One change can need several destinations. For a new gateway default, update
release notes, compatibility and the affected customer guide. For a CI-only
Buildx/cache setup fix, update the runner runbook and PR evidence, with a checked
"None" under runtime compatibility. Do not add a compatibility row or changelog
entry just to prove that a CI workflow changed. A typo fix usually needs only
the corrected text and the PR explanation.

## Classify the effect, not the directory

A change in `.github/`, `build/` or a Dockerfile can change the shipped product.
Renaming a native package, changing runtime libraries in the release image,
removing an architecture, or changing installation/upgrade behavior has user
impact even without a Lua source change. Such changes still need the applicable
product documentation. A helper container or Buildx CLI used only to prepare
specs belongs to maintainer tooling when the shipped artifacts and supported
contract are unaffected.

If a build-tool bump may alter release output, inspect that effect before
claiming "CI only" or "None". State any unverified compatibility risk in the PR
and choose checks that address it. A documentation PR that changes the supported
contract also needs product-impact review; the `.md` extension is not proof of
no impact. Correcting stale instructions to match implemented behavior should
say so, without implying a new runtime behavior was shipped.

The [PR template](../../.github/pull_request_template.md) always requires the
compatibility section. "None (checked: ...)" means explain what was inspected
and why customers/plugins are unaffected. It does not mean skip impact analysis
or add placeholder product documentation. Dependency review applies to tooling
as well as shipped components; distinguish their audiences and risks.

## Separate decisions, implementation and evidence

Read the tracked issue, later maintainer comments and relevant open PRs before
interpreting scope. A later agreed decision may refine an older description.
Distinguish a proposal from an accepted decision and an open PR from merged
implementation. If evidence conflicts or the decision remains unclear, record
that uncertainty rather than silently selecting a new supported contract.

Project rules and stable procedure belong in their owning files. GitHub is the
source for current issue/PR state, review decisions and run results; workflows
and scripts at the relevant SHA show what was implemented. Verify runner
availability, account protection, artifact names and release status when needed
instead of assuming a dated example is still current. A proposed CI tier is not
authorization to implement it. An image from main or a local build is not by
itself an approved release candidate.

Keep project instructions short and link the owning guide for details. When several documents discuss one behavior, update conflicting
instructions and cross-references instead of creating a second competing
procedure. Coordinate overlaps with open PRs and record any required merge
order; do not describe an unmerged dependency as already available on main.

## Report exactly what verification establishes

For a check, name the source SHA, artifact when relevant, environment, command,
result and known limitations. Distinguish local tests, mocked contract tests,
real integration runs and formal candidate evidence. Each proves its own scope.

A job can fail during setup, cache handling, runner communication, assertion
execution or report validation. Identify the failing step and available logs
before calling it a product/spec failure. Exit 137 establishes SIGKILL, not the
reason for it. Keep a suspected cause distinct from an observed fact.

A required job that is queued, running, skipped, cancelled or failed has not
passed. A green lint or contract job does not establish that specs or image
checks passed. Use checks for the current head when assessing the PR; do not
reuse an old commit's green status. If the workflow changed, ensure the new run
uses that workflow revision: rerunning an older run keeps its original commit.

Comparing local specs with the base branch helps diagnose environmental
failures. It does not waive required CI or release checks, approve a new known
failure, or establish that a supported behavior is safe. Follow the
[known-failure policy](../../kyorux/dev/README.md#reviewing-known-failures) and
the applicable release requirements; incomplete or preliminary evidence stays
explicitly incomplete or preliminary.

Documentation changes need checks appropriate to their effect: links, anchors,
commands, consistency and relevant lint. Do not claim a full runtime suite ran
because those checks passed. Privacy, deletion/force-push authorization and
release/publication rules still come from the project instructions; this guide
creates no additional approval flow or exemption.
