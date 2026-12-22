# Candidate evidence manifests

There is deliberately no approved candidate manifest. Copy the report template,
execute the [procedure](../guides/recovery-rehearsal.md), then open an evidence PR.
The schema is enforced by `kyorux/release/check_rehearsal.py` and tested with
synthetic fixtures in `test_rehearsal.py` (never actual release evidence).

Create `<40-character candidate SHA>.json` with these fields:

| Field | Value |
| --- | --- |
| `schema` | integer `1` |
| `candidate_sha` | tagged source commit, not evidence PR commit |
| `review_pr` | integer number of the same-repository evidence PR merged to main that adds or modifies this manifest |
| `review_waiver` | optional object with `approved_by` (merging repository admin's GitHub login), `reason` (non-empty text), and `date` (`YYYY-MM-DD`) |
| `image` | `ghcr.io/kyoruxhq/kyorux-gateway@sha256:<index>` |
| `platforms` | object mapping `amd64` and `arm64` to child `sha256:<digest>` |
| `files` | object mapping each committed report/log path to its hex SHA-256 |
| `runs` | exactly eight objects, source series x mode x architecture |

Each run requires `source_series` (`3.8` or `3.9`), `source_patch` (exact patch),
`source_image` (image at digest), `recovery_image` (same source), `mode`
(`postgres` or `dbless`), `arch`, `target_digest` (matching platform),
`execution` (`native` or `emulated`; ARM64 native), `delivery` (`deck-sync` or
`declarative-file`, according to mode), integer `passed` (>0), integer `failed`
(0), `report` and `log` (paths bound by `files`), and nonempty strings
`environment`, `commands`, `restrictions`, `harness_sha` (full commit SHA).

`scenarios` maps every required scenario to the string `pass`. Required common
keys: `baseline`, `configuration`, `proxy`, `valid-invalid-credentials`,
`upstream-tls`, `recovery`, `change-reconciliation`. PostgreSQL additionally
requires `migrations-up`, `blue-green`, `migrations-finish`, `deck-sync`,
`backup-restore`, `post-backup-revocation`, `credential-encryption`. DB-less
additionally requires `declarative-load`, `declarative-update`,
`restart-persistence`, `previous-image-config`.

Pending or failed scenarios can be recorded honestly while preparing a draft;
they will fail the gate. Counts/strings alone are not approval. By default, the
other maintainer must inspect the checksum-bound reports/logs and APPROVE the final
PR head. Follow the [one-off waiver procedure](../guides/release.md#one-off-review-waiver)
if that maintainer is unavailable. The gate rejects self-review, non-maintainer
review, stale or dismissed approval and maintainer changes requested. A changed
manifest needs a fresh review decision in the PR that changes it.
For an early dry validation use `validate()` locally with the candidate SHA and
a reader for the committed evidence files. The live CLI also verifies the real
merged PR and its approval or recorded waiver.
