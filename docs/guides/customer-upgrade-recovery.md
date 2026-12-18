# Customer upgrade and recovery

Use this with [the migration guide](migrate-from-kong.md) and the exact version's
reviewed rehearsal report. The initial contract is Kong OSS 3.8 and 3.9,
PostgreSQL with decK sync or DB-less with a declarative file, on amd64 and
native arm64. The preliminary development runs are not release certification.
KIC/hybrid are outside the first candidate. Marketplace installation and OS
recovery remain dependent on #51; do not infer AMI validation from image tests.

## Before changing an installation

Record the old and new image digests, per-platform architecture, Kyorux version
and revision labels, package checksum if applicable, config and plugin versions,
PostgreSQL version and migration state, Admin API protection, encryption mode,
secret references and the actual configuration delivery mechanism. Verify the
candidate's reports cover your path. Retain offline/private copies of both
images, declarative files, deployment configuration and required secrets.
`kong version` reports upstream compatibility, not necessarily Kyorux identity.
Independent Kyorux version/package names are tracked in #120 / PR #161.

Choose a maintenance/traffic plan with the service owner, tested backup and
restore access, a configuration write freeze or durable change journal, and
criteria tied to your deployment's service objectives. #51 owns generic
operational-threshold follow-up; this guide assigns no invented SLOs. Stop if
backup restore, required keys, candidate coverage or recovery artifacts are
unavailable. Keep the Admin API private and use an rw token for decK exports;
read-only exports redact secrets and cannot serve as full backups.

## PostgreSQL upgrade

1. Freeze configuration writes, or journal every later creation, update,
   deletion, key rotation and revocation with an ordering/time boundary.
   Preserve a consistent pre-upgrade database backup and its checksum. For
   example, with libpq connection settings provided securely:

   ```bash
   pg_dump --format=custom --file=before-upgrade.dump
   shasum -a 256 before-upgrade.dump
   deck gateway dump --kong-addr "$SOURCE_ADMIN" --output-file before.yaml
   ```

   Use decK's documented token header when authentication is enabled. Exports
   may contain secrets: store them encrypted with restricted access. Test
   restoration to a separate clean database with the appropriate PostgreSQL
   roles/extensions and record the recovery point before continuing.
2. With the pinned candidate image and the existing database connection/secret
   configuration, run `kong migrations up` while the source serves. For 3.8,
   preliminary runs executed `024_380_to_390`; 3.9.4 had none pending. Inspect
   the actual candidate's output and fail on errors or unexpected migrations.
3. Start candidate nodes beside the source. Use the pinned decK version to
   deliver the desired YAML: `deck gateway sync --kong-addr "$TARGET_ADMIN"
   desired.yaml` (add the securely supplied Admin API header). This command
   reconciles configuration and can remove entities: review the diff first.
   Compare exports, then verify health, routes, upstreams/TLS, proxy behavior,
   plugins and valid/invalid credentials. Shift traffic only after these pass.
4. Drain and stop source nodes before `kong migrations finish`. Capture output,
   repeat the checks, perform the agreed subsequent configuration update and
   verify its effective state. Keep the backup and change journal. Delay
   enabling credential encryption until adoption is accepted.

## PostgreSQL recovery

Forward migration success does not establish downgrade safety. The supported
path is the pinned source image against a restored pre-upgrade backup, even
where a diagnostic run started Kong on a migrated database.

1. Stop configuration writers and isolate candidate traffic. Preserve the
   current database and journal for investigation; do not overwrite the only
   copy of either database. Provision a separate clean recovery database.
2. Restore the pre-upgrade backup, for example
   `pg_restore --exit-on-error --no-owner --dbname="$RECOVERY_DSN"
   before-upgrade.dump`, with access/roles verified for your installation.
   Run this only against the designated clean recovery database. Check exit
   status, database state and the backup identity; do not rerun forward
   migrations with the candidate on this recovery database.
3. Start the pinned source image pointed to the recovery database. Reconcile
   approved post-backup changes using the journal and source-compatible decK
   configuration. Restoring a backup loses later changes, including revocations:
   a revoked key may become valid again. Reapply deletions and revocations
   before allowing traffic. Verify revoked and invalid keys are rejected and
   expected valid keys work. If the change journal is incomplete, keep traffic
   isolated until the service/security owner resolves the uncertainty.
4. Keys created/rotated with Kyorux encryption cannot be used by Kong. Either
   restore a backup from before encryption and reconcile later changes, or
   securely recreate the affected keys for the source version. Plaintext keys
   stored before encryption worked in preliminary runs. A decryptable decK
   export with an rw token is sensitive; hash mode cannot recover plaintext.
   Retain master keys securely while recovery needs them. Do not disable
   encryption and assume existing ciphertext has become usable.
5. Verify startup, configuration exports, proxy requests, upstream and TLS,
   valid/invalid credentials and post-backup revocations. Then authorize the
   traffic switch and resume writers. Record lost/recovered data, reconciliation,
   restrictions and evidence in the report. Keep the failed environment isolated
   until its retention/cleanup decision is approved.

## DB-less upgrade and recovery

Keep a versioned copy and checksum of the old declarative file, deployment
settings and pinned image. Validate the desired YAML on the candidate, deploy
it as the durable `KONG_DECLARATIVE_CONFIG` file on every node, and start/swap
nodes using the pinned candidate. Check proxy/auth behavior. Apply a later
configuration update using your actual delivery system, persist it on disk and
restart to verify it survives. `POST /config` changes memory only; either update
the durable file as well or make the delivery system reliably reapply it after
restart. Record both mechanisms and their failure handling.

For recovery, pause reconciliation so it cannot immediately restore the failed
version. Select the previous image and a source-compatible declarative file,
reconcile later changes and revocations, replace the durable file on every
node, and restart. If the system uses POST /config, reapply the selected file
and verify the next restart loads the same effective state. Assert that the
failed update is absent where intended, expected valid keys work, invalid and
revoked keys fail, and upstream/TLS routes work before resuming traffic and
reconciliation. An old Git revision alone can reactivate a revoked credential;
review the change journal here too.

Report an affected distribution version to the maintainer with its digest and
symptoms. Withdrawing a version cannot change your running nodes;
upgrading or recovering them remains an explicit customer operation.
