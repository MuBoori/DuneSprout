# Operator-run PostgreSQL network qualification probe

The installed `framework-pq-deployment-probe` exercises an independently configured primary and standby through the installed `framework-db-pq.operator` connector and the typed `Postgres.Read_router`. It reads one fixed qualification view from each endpoint. It has no configuration discovery, provisioning, write credentials, automatic failover or administrative controls. Treat the two-ended network run as a separately authorized deployment operation. The repository test uses owned PostgreSQL 19.0 processes and loopback on one machine.

The two-host procedure exercises application SQL reads through the operator connector and requires separately approved endpoints and replication. The version 2 combined server policy and its physical relay mode use loopback. The version 4 private-pair policy can admit one enrolled physical sender through the observed WAL owner. The version 5 policy admits a separately enrolled application to read a recovering standby. The SQL probe described here uses the ordinary operator connector. Its result covers the fixture views and replay observations. The private listener, WAL transport and standby reader have separate qualification gates. Those gates have passed across isolated network namespaces on one host. Independently provisioned hosts still require a deployment run. [Private-pair and standby-reader qualification](pq-postgres-private-pair-enrollment.md) · [Installed WAL preflight](pq-postgres-wal-installed-startup.md)

Container run note: the installed probe's `--check-private-standby` and `--authorized-private-standby-read-only` modes also ran on disposable containers in one colima VM on one Mac (not independent machines), in the `postgres-02` row R9 of [postgres-container-hosts-2026-12-20](postgres-container-hosts-2026-12-20.md). `--check-config` and `--authorized-read-only` were not run there, because the application reaches the primary only through a co-located socket. That run is not a deployment run on independently provisioned hosts, which this procedure still requires.

## Set up the fixture

1. Obtain authorization for the exact network targets and a disposable qualification database. Use the site's reviewed PG19 server guard, certificate-only principal mapping and protected TLS profile. Use independently approved client trust bundles and distinct read-only logins. Retain each endpoint's durable revocation floor and approved generation digest. [SQL server guard provisioning](pq-postgres-sql-server-guard.md) · [Operator connector provisioning](pq-postgres-operator-design-2026-12-05.md)
2. Before opening the probe, independently establish the physical replication relationship through the approved administrative channel. Verify the system identifier and the relevant timeline and observe that the standby's WAL receiver follows the intended primary. Use one stable replication lineage throughout this exercise. Two unrelated endpoints can report similar WAL positions.
3. Have the fixture owner apply the installed `share/framework-db-pq/deploy_fixture.sql` ([source](../../bin/pq_deployment_probe/deploy_fixture.sql)) on the authorized primary. Use the matching current probe and fixture SQL on a fresh qualification database. Each marker row receives a new UUID as evidence of its contents. The probe compares the baseline UUID across endpoints in both phases and the second UUID after catch-up. It returns only the phase or refusal stage. Give both probe logins `CONNECT` on this fixture database, `USAGE` on `public`, and `SELECT` only on `public.fw_deploy_marker` and `public.fw_deploy_route_status`. Revoke ambient fixture database creation and temporary-object rights and unneeded schema or role grants. The fixture view checks selected effective privileges on the fixture, including column-only mutation grants on the marker table and status view. It also rejects roles that can delegate database CONNECT, public schema USAGE, or SELECT on either fixture relation or any of its columns. The probe checks the login and every role it can assume through a PostgreSQL SET membership chain. Review membership administration, predefined roles and privileges outside the fixture separately.
4. Use the `framework-pq-deployment-probe` executable and transport helper from the same reviewed `framework-db-pq` installation. The package installs the probe under `bin/` and the helper under `lib/framework-db-pq/`. The probe reads the provisioned view using a fixed typed query. [Probe source](../../bin/pq_deployment_probe/main.ml)

Prepare an operator-controlled input file. Use an absolute trusted helper path, separate private socket parent directories, the approved lowercase SHA-384 digests, and the current durable inclusive floors. The file uses ASCII `name=value` lines with a final newline and an 8,192-byte limit. Feed the file on standard input so bundle paths, role names and digests stay out of the probe's command-line arguments. The verified helper runs under the same trusted deployment account.

```text
helper=/operator/install/lib/framework-db-pq/framework-pq-transport-helper
database=qualification
phase=paused
fence=0/1
primary_role=qualification_primary
primary_directory=/operator/private/primary
primary_sequence=17
primary_floor=16
primary_bundle=/operator/private/primary.bundle
primary_sha384=<approved 96-character hexadecimal digest>
standby_role=qualification_standby
standby_directory=/operator/private/standby
standby_sequence=21
standby_floor=20
standby_bundle=/operator/private/standby.bundle
standby_sha384=<approved 96-character hexadecimal digest>
```

## Check the configuration offline

Run `framework-pq-deployment-probe --check-config < approved.conf` before scheduling the two-host exercise. This command uses the live probe’s parser to check the bounded input, role and directory separation, generation floors, digest spelling, phase and WAL fence. It reads stdin and leaves the helper, trust bundles, databases and sockets untouched. Bundle contents, peer identities and replication state require the separately authorized live read.

A valid input exits 0 and writes `{"schema_version":1,"operation":"check-config","valid":true}` to stdout. Invalid input exits 2 and reports `valid:false` on stderr. An unreadable input exits 1 and reports `input_unavailable` on stderr. The package installs the [offline result schema](../pq-postgres-config-check-v1.schema.json) under `share/framework-db-pq/`. Read the same schema offline with `framework-demo schema pq-postgres-config-check-v1 --json`. Use `--help=plain` to list the offline and live invocations.

## Observe lag and catch-up

- Verify that baseline marker 1 has replayed. In the authorized administrative channels, pause standby replay and confirm the state is `paused`. Commit marker 2 with synchronous commit on the primary, then sample its `pg_current_wal_flush_lsn()`. Use the sampled position in place of the example fence. Confirm the standby has streamed at least through this position while still paused before starting the probe.
- Run `framework-pq-deployment-probe --authorized-read-only < approved.conf`. The primary must see both markers and report a flushed position at or above the fence. The standby must see marker 1, miss marker 2, report that it is paused, report durable receive at or above the fence, and report replay strictly below it. Both reads must use the expected database, effective and session login, recovery state and read-only transaction.
- Resume replay via the approved administrative channel and wait for marker 2 to replay. Set `phase=caught_up` with the original fence and rerun. The standby must report `not paused` and must see both markers, with receive and replay at or above that same fence. Resume a paused standby when terminating the exercise. Dispose of the fixture separately.

The [v1 result schema](../pq-postgres-deployment-result-v1.schema.json) describes both output shapes. The operator package installs a copy under `share/framework-db-pq/`. The demo also exposes it offline with `framework-demo schema pq-postgres-deployment-result-v1 --json`. Success exits 0 and emits one JSON line on stdout with the observed phase. Refusal exits 2 and emits one JSON line on stderr with a fixed stage code. Probe output contains no host, role, database, approval digest, bundle path, TLS material or WAL position. The probe does not attest the cluster pairing, the server-side guard configuration, app-specific grants or tenant RLS, network replication transport, or behavior during promotion. Keep those facts in the deployment acceptance record separately.

The installed package qualification runs the same probe against the existing physical standby fixture. It checks both phases, disproves the opposite expectation in each phase, refuses invocation without explicit authorization or with contradictory configuration before connecting, and rejects a column-only update granted directly or through an assumable nested role. A read-only role chain passes. Removing the SET permission on the nested membership makes its non-inherited update grant unreachable and restores acceptance. Run it with the [installed routing qualification command](pq-postgres-operator-design-2026-12-05.md#installed-read-routing). A passing loopback run qualifies the probe and its observable conditions. Record independent real two-host execution separately.

## Paired qualification with an approved v5 standby

Use this mode on the application host with its private Unix connection to
the primary and its separately approved v5 network connection to the
standby. The executable uses a dedicated local primary reader before it
starts the verified standby helper. Each live invocation requires the
explicit authorization flag. The ordinary probe and its existing fixture
contract retain their earlier behavior.

### Offline approval and projection

Prepare the exact v5 declaration with the independently retained approval
fingerprint in `expected`. The accepted keys are `standby_host`, `app_host`,
`standby_address`, `app_address`, `port`, `system_identifier`, `server_dns`,
`server_ca_spki`, `reader_role`, `database`, `reader_cn`, `reader_ca_spki`,
`evidence` and `expected`. Text input is newline-terminated `name=value`
lines. Offline input may also use a JSON object with the same string fields.
Both representations are bounded to 8,192 bytes.

```sh
framework-pq-deployment-probe --check-private-standby < approved-standby.conf
framework-pq-deployment-probe --project-private-standby < approved-standby.conf
framework-pq-deployment-probe --check-private-standby --json-input < approved-standby.json
```

The check emits a fixed decision. Projection intentionally exports the exact
approved `snapshot` and `policy` strings for the two owner-only v5
configuration files. Keep that output in the authorized deployment
workspace. Both commands operate on stdin and stdout or stderr. They leave
the filesystem, database and network untouched. [v5 configuration files and
literal HBA rule](pq-postgres-private-pair-enrollment.md#admit-read-only-standby-sql-from-a-separate-application-peer)

The matching schemas `pq-postgres-private-standby-input-v1` and
`pq-postgres-private-standby-output-v1` are installed under
`share/framework-db-pq` and available through
`framework-demo schema NAME --json`. The schema checks representation.
The offline executable also enforces the unsigned 64-bit identifier range,
relationships between declaration fields and the independent approval
fingerprint.
[Input schema](../pq-postgres-private-standby-input-v1.schema.json) ·
[Output schema](../pq-postgres-private-standby-output-v1.schema.json)

### Provision the disposable probe database

Have the authorized owner apply the installed `deploy_fixture.sql`, the
`framework-db/read-fence-observer.sql` setup and the separately versioned
`deploy_fixture_v2.sql` on the primary so both views and the observer replay
on the standby. Keep the database free of other application data.
[Receiver observation and owner role](../postgresql-read-fences.md#database-preparation)

Use two dedicated login roles with no role memberships. Only one role is
mapped by the private local Unix HBA rule for the primary qualification
connection. The other is the exact enrolled v5 standby role. Grant each
`CONNECT` on the fixture database, `USAGE` on `public` and
`framework_read_fence`, `SELECT(id,witness)` on `public.fw_deploy_marker`,
and `SELECT` on `public.fw_deploy_route_status_v2`. Grant `EXECUTE` on
`pg_catalog.pg_control_system()`, `pg_catalog.pg_control_checkpoint()` and
`framework_read_fence.receiver_timeline()`. The primary query uses the
current insertion timeline. The standby uses the checkpoint and active
receiver timelines. Revoke ambient temporary object and schema creation
rights. Keep administration and marker writes under the fixture owner's
separate credentials. The view rejects mutating and delegable authority on
all three fixture relations, including the v1 view. It only needs the v2 view
and the two marker columns for observations.

### Run the paired checks

Extend the approved standby declaration's text fields with the following
values. Supply the independently provisioned database OID and timeline in
canonical decimal. Use the exact helper built with the probe and the approved
standby-reader-purpose bundle.

```text
primary_socket=/operator/private/primary
primary_port=5432
primary_role=qualification_primary
helper=/operator/install/lib/framework-db-pq/framework-pq-transport-helper
standby_directory=/operator/private/standby
standby_bundle=/operator/private/standby.bundle
standby_sequence=21
standby_floor=20
standby_sha384=<approved 96-character hexadecimal digest>
database_oid=<approved database OID>
timeline=<approved physical timeline>
phase=paused
fence=<sampled WAL flush position>
```

Verify baseline marker 1 has replayed. Pause standby replay through the
separately authorized administrative channel, commit marker 2 on the primary
and sample the durable flush position. Confirm the standby has received at
least that position. Run the probe with `phase=paused`.

```sh
framework-pq-deployment-probe --authorized-private-standby-read-only < approved.conf
```

Resume replay and run again with `phase=caught_up` and the original fence.
If the sampled flush is ahead of the last complete replayable record, commit
a subsequent owned WAL record without changing the sampled fence. Resume any
paused replay on fixture cleanup. The executable issues only its fixed typed
read. It checks the configured role, read-only transaction, recovery state,
database OID, system identifier, timeline, marker witnesses and phase
thresholds. It never retries or falls back to the other reader.

Live success exits 0 with one JSON line containing the version, operation and
phase. Refusal exits 2 with one JSON line on stderr containing a fixed stage.
Input, warmup and observations share a 15-second monotonic work cutoff.
The command reserves five seconds of the 20-second budget for cleanup.
The helper closes its control pipe, gets up to three seconds to exit
gracefully and is signaled and reaped if needed. The command checks elapsed
time after releasing owned scopes before emitting success. The 20-second
check measures elapsed time and the helper shutdown provides the actual
cleanup mechanism. These durations depend on the OS being able to terminate
and reap its owned child.

The paired result covers the two authenticated fixture observations on the
approved topology. Physical sender identity, firewall behavior and physical
host and custody independence require their own deployment evidence.
[Installed private bridge qualification](pq-postgres-private-pair-enrollment.md#admit-read-only-standby-sql-from-a-separate-application-peer)
