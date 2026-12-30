# postgres-02 and postgres-04 on disposable container hosts, 2026-12-20

**Topology (spec Amendment 12, Open question 1, verbatim):** two disposable PostgreSQL 19 containers (plus an application container and an adversarial interposer) on one internal bridge inside one colima VM on one Mac; shared kernel, engine and operator; not independent machines.

Production deployment qualification stays a separate operator duty. It is not shown here. An operator qualifies the intended site with the [deployment probe](pq-postgres-deployment-probe.md) procedure, on independently provisioned, separately authorized hosts, with its own custody, firewall and inventory evidence.

This record makes no claim of production readiness or Laravel parity. It changes no status. Acceptance statuses and item texts change only after an independent review of this record (spec Amendment 12, Open question 5). That review and the user's decisions on it are summarized under [Review](#review).

Design and decisions: [spec](../superpowers/specs/2026-12-07-postgres-container-hosts-design.md), Amendments 1–12. Procedure and the full run history: [local container infrastructure](pq-postgres-private-docker.md), sections "postgres-02 container hosts (Task 5)" through "Container-hosts alias (Task 7)" and its fix round 1.

## Summary

| Item | What the runs show | Final lines |
|---|---|---|
| `postgres-02` | R1–R10 all pass, in dev and release, at one revision | `PASS postgres02-container-hosts dev 10/10 residual=noowners-socket` and `PASS postgres02-container-hosts release 10/10 residual=noowners-socket` |
| `postgres-04` | P0, P2, P3, P4 and P6 pass. P1 is partly observed and P5 is partial (Amendment 10). | `PARTIAL postgres04-container-hosts <profile> 5/7 full partial=P1,P5 residual=noowners-socket` in both profiles |
| Whole alias | 15 of 17 rows full, 2 partial | `PARTIAL container-hosts 15/17 partial=P1,P5 residual=noowners-socket` in both profiles, exit 1 in required mode |

There is **no** `PASS container-hosts` line. The alias has never printed one at this revision, and none is cited here. The plan's criterion "the full `PASS` lines from both profiles" is met for `postgres-02` only: its step printed `PASS … 10/10` in dev and in release. For the whole alias and for `postgres-04`, the actual lines are `PARTIAL`, and they are quoted as partial. A `PARTIAL` run is never a pass, whatever its exit status (spec Amendments 11 and 11a).

## Run identity

| Field | Value |
|---|---|
| Source revision | `9786c9fda125a218a9b423bc063e71c801eae340` (`9786c9fd`), named in both result files |
| Profiles | `dev` and `release`, one alias run each, `FRAMEWORK_CONTAINER_HOSTS=required`, `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, context `colima` |
| Run date | 2026-12-20 (dev 294 s, release 303 s) |
| Exit status | 1 in both (PARTIAL in required mode) |
| Hosts image | `buildpack-deps:trixie` linux/arm64, ID `sha256:53cc146418fe93a530d1e2dc2deac5ed5b075e3612d5e17ab3b5f6bfaade48fb` |
| Isolation-check image | `postgres:16` (16.16), ID `sha256:ce81150802644ddfac1db4da9e63be6f2a3818aa6ee98a7a28838aeea65dc37a` |
| PostgreSQL on the hosts | 19.0 from `postgresql-19.0.tar.bz2` (`a89fd70e…692d`), OpenSSL 3.5.10 (`809c7302…ca03`) |
| Container engine | Docker Engine 29.5.2 server, linux/arm64, API 1.54, containerd v2.2.4, runc 1.3.5 |
| VM | colima 0.10.3 (git `00f6c297e92a82c04a4ab507db0a61435650d7e8`), macOS Virtualization.Framework (`vz`), aarch64, runtime docker, mount type virtiofs |
| Mac | Darwin 25.6.0 arm64, Docker CLI 29.8.0 |
| Engine socket | `unix:///Volumes/Example/colima/default/docker.sock` (the real path of `~/.colima/default/docker.sock`), residual `noowners-socket` |

The engine server version and the `vz` VM are in the committed record. The colima version, containerd, runc and the CLI version were read on 2026-12-20, after the runs, with `docker --context colima version`, `colima version` and `colima status` (read-only). Colima was not stopped, restarted or reconfigured for these runs or for this record.

Later commits do not change the evidence. `3bcdad95` changed only the two record files that the stage binding excludes. The Task 8 commits change only documentation. They do rebind the stage (spec Amendment 6), so any new run on a later revision needs a stage rebuilt from that revision.

## Artifact digests

All values are pinned in `test/pq_containers/artifacts.json`. Both result files repeat only the native and stage tree digests and the two image IDs; the probe, helper, relay, packer and OpenSSL digests are in `artifacts.json` only.

| Artifact | Value |
|---|---|
| Inputs volume `fw-pq-inputs-19570ec857ea5a03` | `inputs.sha256` SHA-256 `19570ec857ea5a03577526771cec53d6720ae61ea3f8580a3b459977411aa07b` |
| Native volume `fw-pq-native-a044d6ef56d65281` | sealed tree `a2c5902e9507ba4c3760b2b3ab2745a608251c697ee906bd3f068c3adda39cd8`; recipe `a044d6ef56d652810b21883e465575e04c438627f6270f6e431b58b1f86fd3c6`; `native-artifacts.sha256` `d46a8e71688d28b2036b9ab1d9a0387db7d9f30ed1896e780754cb3337958f49`; build script `b6727388823566fc5ab2940473a8363b0b9e79e92aac07fddad03222e16d7c40` |
| Native `postgres` / `psql` | `539c2d3b0d2c353b9ccea68c01a0a898333910ebab7cdc717df04a8a9d94fcbc` / `85b899792ff4d4daf07e0700d21896f0ee3b60dc526f7bf62f7928eaa5464892` |
| Native server OpenSSL `libssl.so.3` / `libcrypto.so.3` | `756735f106b2fbde2450715e9f2ec332bb41b4ed436169a15c8758d8b53634be` / `423d13a759becf46e0170ead58086643ec8c70646e57e918c5910056f49f2dea` |
| Native client OpenSSL `libssl.so.3` / `libcrypto.so.3` | `ca0ffdcee77c8f11669e57dfd44ad67e7516e47fddf98762662e82254b08c969` / `c14abc744de1cc7f984636227cccea3c5adbea86cd4a7f381b45932428ca6111` |
| Dev stage `fw-pq-stage-9786c9fda125-dev` | sealed tree `3bc7c55743d24f28c7e4338bf8acf73bbbfdc469016a2003df1313a6647d0854`; recipe `5dce130208ce50d488d43c9b019fcbc22889be0d6296b71bf2abced7290d0658` |
| Release stage `fw-pq-stage-9786c9fda125-release` | sealed tree `5019b74af8342ad2164e2bde63d111ed64f50c4b6f9b0509b30001d2425f7d19`; recipe `f2a418aad84146f52787ae27c354a4173f0cf43961d7639c10d795f75b2870f6` |
| Both stages | revision `9786c9fd`; source digest `1e247be06ac876daec9b877e14c3966c5c41923eb8df8bdb94e6c8c1963c6656`; archive `633f89572a39f46c72806711e2684c22c5ffa52d1c5a4df8d3e8289c5f462953`; OCaml 5.5.2, dune 3.25.0; non-SSL libpq 15.20 `49d4bbc3bacdaace0d9989e7e40538e04c835b51bae3bfaaa35236bf97668859` |
| Transport helper (both stages) | `d4e6811198f4903ed8cd5f35b325c93c02cf189fd10b4fa85cad8f33342f1d90` |
| WAL relay (both stages) | `8e29fbe9ad88837b1bc49897965412c689ca8f4012e6d540755884667331f154` |
| Generation packer (both stages) | `016d307db5a33e197a8f5a76ce0a57fca991fa3058d8c25770147656e5f9136a` |

Probe digests differ by profile:

| Probe | Dev | Release |
|---|---|---|
| deployment probe | `5f0c54f471d97a052400e33f3ecd9e1cf178ff2c266365031a2c6e05f05f28d2` | `2cd419ed8290fa0466ef5ded8f9d7812a551305df7a06b9e946ddd1b999a06d9` |
| driver probe | `c6e1a85eff683a36e029a4a539ec09ab53617feddf2faba3db9ac8c9e83ab743` | `0d8dc8d2c10e1c76c54801fa19ecb6371cf900b427d05941ccc9caab8f2dc421` |
| generation probe | `1d5cd47243a9a2576869887bc463d06e34708565c76966afc075038872fa60f1` | `5f2685c03bcc3dc0efd9954cd7f55213d387db8dda0773eb4df4ed64fc9b0fbc` |
| relay bridge probe | `2082b84be6b9cf481c06479420eee6f6c5095f86d2092d4037dea10399c01c66` | `a09a70355535b97f03d4415a04c2d7b520aa94da400dd29627ed0c7d9585d137` |
| router bridge probe | `ec66f517159fb94db78fcf0d99d5ec5ca6cd9b1c9bf05eea46248ffe44a2b83f` | `fc01039a7b96ad315d07e00389cfb36e6232391bb6056a82a38d5c4ad5fc2f0c` |
| router probe | `ae08ecf27ffb8bd8dbb6b2c92a4ecb1400009a78cc3a22f98284aea0dadba773` | `f0da0f92d71f5ca08f3169a297ea7dc472ed940c71ea3540443c4c5dd195b3c6` |
| SQL bridge probe | `8b17b9bfa77349154d49a80807ba48d0a9fcc80d008f514a2d7cffaa3d66e9d0` | `7cb7556ef2ad22875611d9f742610d38973b5625b169a34aa798013b8cfbdabe` |
| standby fence probe | `6c069afbec558bdb42ad91457ea312bde8685f64800d349d9feb33e6a92dae46` | `c8572fbf45db957ea7079aaa4b0b8618ffbc3c5c62cb33f19e390e265d5e5e59` |
| standby reader probe | `ce9f6b77e4c6cd3ad44c30efb8cd9ad37684f7ab5b8e9071c1784e41aaf29782` | `7ec7e5da554611ab93d58e8fca7539de6121e836cda993c18375f3377d9c1e29` |
| tenant standby probe | `1ae3faf0c4b9d7afc78456894c5a8a1247e401536c32de9b654b4bb4fa115076` | `d50893d2e9393d9c481f26995b3f3efcf79865bcd010ce82457463e898a9de0b` |

Each stage build logged `PASS stage-build <volume> sha256=<tree> residual=noowners-socket`. Preflight on the native volume and both stages printed `READY residual=noowners-socket`.

## Final lines

Command, from the checkout at `9786c9fd`, once per profile. The stage pins in `test/pq_containers/artifacts.json` were uncommitted at run time; they landed in `3bcdad95`. The stage binding excludes that file (spec Amendment 6), so both stages still bind to `9786c9fd`.

```sh
FRAMEWORK_CONTAINER_HOSTS=required FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1 \
  opam exec --root .opam-root --switch . -- dune build @test/pq_containers/container_hosts --force [--profile release]
```

Dev, step lines in order:

```text
READY residual=noowners-socket
PASS private-docker-isolation postgres 16.16 (Debian 16.16-1.pgdg13+1) residual=noowners-socket
PARTIAL postgres04-container-hosts dev 5/7 full partial=P1,P5 residual=noowners-socket
PASS postgres02-container-hosts dev 10/10 residual=noowners-socket
PARTIAL container-hosts 15/17 partial=P1,P5 residual=noowners-socket
```

Release, step lines in order:

```text
READY residual=noowners-socket
PASS private-docker-isolation postgres 16.16 (Debian 16.16-1.pgdg13+1) residual=noowners-socket
PARTIAL postgres04-container-hosts release 5/7 full partial=P1,P5 residual=noowners-socket
PASS postgres02-container-hosts release 10/10 residual=noowners-socket
PARTIAL container-hosts 15/17 partial=P1,P5 residual=noowners-socket
```

Each run wrote a `container-hosts-result.json` that is valid under [the result schema](../pq-postgres-container-hosts-result-v1.schema.json): `schema_version` 1, `hosts` "containers in one colima Linux VM, not independent machines", mode `required`, the revision, both image IDs, the native and stage digests, residual `noowners-socket`, steps `ready`, `pass`, `partial`, `pass`, rows P1 and P5 `partial` with their Amendment 10 reasons, every other row `pass`, outcome `partial`, exit status 1.

The two outputs are identical apart from the profile name, the timings and R10's system identifier (each run creates a fresh cluster).

## Isolation

The isolation step showed, on the `postgres:16` image and the fixture bridge `172.30.249.0/24`:

- the bridge is internal, IPv4-only, with isolated gateway mode;
- both containers joined only the owned bridge, with no published ports and no default routes;
- Linux refused a TEST-NET connection from both containers before transmission;
- on the Mac, `route -n get 172.30.249.10` found only the default route (no packet sent). This shows only the Mac's routing, not the VM's filtering (Amendment 4);
- cleanup removed 2 containers and 1 network by label; the counts of other containers, networks and volumes were unchanged (1, 4, 9).

The `postgres-02` and `postgres-04` steps repeated the per-container checks on `host-a` (172.30.249.10), `host-b` (172.30.249.11), `app` (172.30.249.12) and, for P rows, the interposer (172.30.249.13): one network, no published port, no default route, TEST-NET refusal, only the expected volume mounts (native and stage read-only; Host A's socket volume read-only in `app`), no engine socket. The interposer's root file system is read-only and its only writable storage is a bounded tmpfs.

The engine inventory taken before and after the runs differs only in the stage volumes: the new `fw-pq-stage-9786c9fda125-*` pair was built and the superseded `fw-pq-stage-d4cd8bbdb9e4-*` pair was removed by exact name. `crawler-db-1`, `crawler_default` and the user's other volumes were unchanged.

## postgres-02 rows R1–R10

Each row passed in dev and in release. The topology follows Amendment 8: `app` reaches Host A (the primary) only through a socket volume that Host A exports, which is local IPC and not a network claim. PostgreSQL TCP is qualified only from `app` to Host B (the standby) and between the hosts.

| Row | Requirement | Result in both profiles | Observation channel |
|---|---|---|---|
| R1 | Primary and replica selection | `Fresh` was served by Host A over the co-located socket: one `fw_primary_reader` SELECT in Host A's log, none in Host B's; Host A not in recovery. `May_lag` was served by Host B over v5 PQ TLS: one `qualification_replica` SELECT each in Host B's log, none in Host A's; Host B in recovery. In both stage builds, the router's swapped or duplicated endpoint witnesses were refused at compile time in native and bytecode. | Probe output; both server logs (session user in the log prefix); `pg_is_in_recovery()` over the admin channel. The compile-time half (swapped or duplicated witnesses refused, `check_router_types.py`) passed in both stage builds, logged as "rejected swapped or repeated endpoint roles" |
| R2 | Read-after-write | With Host B's replay paused after it received the write, `Fresh` saw the marker and `May_lag` returned none. After replay, `May_lag` saw it. The write ran once on Host A as `fw_route_writer`; no INSERT reached Host B; the primary reader's INSERT was refused with 42501. The v5 fence refused the unreplayed write until catch-up, and the deployment probe reported both `paused` and `caught_up` (R9). The harness checks that both phases occur, not their order. | Probe output; both logs; admin-channel replay pause and resume |
| R3 | Lost acknowledgment, no replay | A lost COMMIT acknowledgment gave `Commit_unknown` after one callback. Host A's log has one INSERT and no retry. A fresh `Fresh` read as `fw_primary_reader` saw the committed row. Recorded negative: `outcome commit-unknown-one-callback, inserts 1, fresh_reader fresh some unknown`. | Probe output and Host A's log |
| R4 | Separate least-privilege credentials | Host A logins `fw_deploy_primary_reader`, `fw_fence_writer`, `fw_guard_reader`, `fw_migration_owner`, `fw_primary_reader`, `fw_route_writer`, `fw_wal_observer`, `qualification_replica` and `unapproved_replica`, plus `fw_admin` (bootstrap superuser, admin channel only) and `fw_wal_receiver` (REPLICATION only). None of the others has superuser, CREATEROLE, CREATEDB, BYPASSRLS, REPLICATION, CREATE on the database, a grant option, or TRUNCATE, REFERENCES or TRIGGER. Reader logins hold SELECT only; Host B's replayed catalog is the same. Only `fw_migration_owner` may create in schema `public`; it owns the migrated tables, migrated over Host A's Unix sockets only, and its `CREATE ROLE` was refused with 42501. The floor-cluster logins are checked the same way. The grant-option check reads `information_schema.column_privileges` only, so a grant option on a table-level privilege that has no column form, such as DELETE, is not checked. Negatives below. | Catalog reads over the admin channel; probe output; both logs |
| R5 | Tenant scoping, writes (Host A local socket) | `Tenant_notes` bound to tenant 1 as `fw_fence_writer` created, updated, found and removed its row. Update and remove of tenant 2's row returned false and left it unchanged. A repository bound to tenant 2 was refused on use. A revocation during an open unit waited on the binding lock until the unit committed, and the next write gave `Unsafe_role`. | Probe output |
| R6 | Tenant scoping, remote reads (Host B over PQ TCP) | Through the v5 tenant reader: tenant 1's rows visible, tenant 2's row absent, the ungranted projection failed with 42501; lag, RLS, OID, delegable-grant, binding and generation refusals; the fence refused an unreplayed write and returned it through v5 after catch-up. | Probe output and Host B's log |
| R7 | Remote replica over qualified TCP | Host A logged 6 TCP sessions, all from 172.30.249.11: 2 admitted by the guard and 4 refused, each in its own session. Host B logged 23, all from 172.30.249.12: 19 admitted, 4 refused. Both equal the expected counts, and a mismatch fails the run. Listeners: Host A 172.30.249.10:55432, Host B 172.30.249.11:5432, `app` none besides the engine's loopback resolver 127.0.0.11. Each admitted TCP session logged its own guard authorization line. The guard writes that line only after its per-session server-side profile check: TLS 1.3, `TLS_AES_256_GCM_SHA384`, `MLKEM768`, an ML-DSA-65 peer signature, no resumption and ALPN `postgresql` (`server_guard.c`, `cert_policy.h`). R7 reads no TLS parameters itself; they were read directly only on the three P1 sessions. The user accepted the per-session authorization line as satisfying R7's "every TCP session passes P1" (spec Amendment 12a, U-1). | Both server logs, matched per session; listener sockets in each container |
| R8 | Endpoint loss and promotion | Host B stopped: `May_lag` failed and `Fresh` was served once by Host A, none on Host B. Host A stopped: `Fresh` failed and `May_lag` was served once by Host B, none on Host A. Promoted Host B refused the existing session (`promotion_refused`) and a fresh one (v5 guard refusal, one receipt, no business statement). | Probe output and the surviving host's log |
| R9 | Deployment probe controls | 11 outputs of `framework-pq-deployment-probe --check-private-standby` and `--authorized-private-standby-read-only` matched the v1 output schema, including `paused` and `caught_up`. Refusals: wrong approval (no connection, no read), wrong role and wrong database OID (no standby dial), the temporary column grant, the lag control; the relay refused the `/24` HBA rule (no `START_REPLICATION`) and the revoked generation (no sender). `--check-config` and `--authorized-read-only` are not run (Amendment 8). | Probe JSON validated against `docs/pq-postgres-private-standby-output-v1.schema.json`; both logs; relay outcome |
| R10 | Lineage out of band | Same `pg_control_system()` identifier on both hosts (dev `7721132061247439099`, release `7721133363317244156`). Host B's `received_tli` equals the fixture's initial timeline, 1; Host A's checkpoint timeline is read but not compared. Host A's `pg_stat_replication` shows the sender streaming to 172.30.249.11 over TLSv1.3 with `TLS_AES_256_GCM_SHA384`. Host B's `pg_stat_wal_receiver` streams from the relay's local socket directory `/qa/relay-local`, and the relay dials 172.30.249.10:55432 (Amendment 8). | Admin channel on both hosts |

The 20 recorded `postgres-02` negatives, identical in both profiles, each matched its expected evidence:

| Negative | Observed |
|---|---|
| R4 crossed role certificate (Host B, same CA) | refused; 1 receipt, 1 guard refusal, no business statement |
| R4 crossed role certificate (Host A, SQL CA with WAL DN) | refused; `28000 certificate authentication failed for user "fw_guard_reader"`, no statement |
| R4 crossed role certificate (Host A, WAL certificate) | refused; the same `28000` reason, no statement |
| R4 CA separation (SQL DN from the WAL CA) | refused; `28000 FWPQ login profile refused` |
| R4 temporary column grant with grant option | `tenant-v5-delegation-refused`, no lookup |
| R4 revoked primary reader SELECT | `Fresh` failed (database error); the standby reader was activated first (1 session), then Host B logged no further session and no statement |
| R4 revoked standby reader SELECT | `May_lag` failed (database error); no statement on Host A |
| R4 migration owner creates a role | psql exit 1, denied, no role created |
| R9 over-broad `/24` HBA rule | `relay_refused`, no `START_REPLICATION` |
| R9 revoked WAL generation | `generation_refused`, no sender |
| R9 revoked generation (tenant reader) | `tenant-v5-generation-refused`, no lookup |
| R9 wrong approval | refused at the configuration stage; no connection, no read |
| R9 wrong role or database OID | refused at `primary_observation`; no standby dial, no read |
| R8 promoted Host B (existing session) | `promotion_refused` |
| R8 promoted Host B (fresh session) | refused; 1 receipt, 1 guard refusal, no business statement |
| R8 Host A loss | `Fresh` error, `May_lag` ok; 1 standby lookup, 0 primary |
| R8 Host B loss | `Fresh` ok, `May_lag` error; 1 primary lookup, 0 standby |
| R3 lost COMMIT acknowledgment | `Commit_unknown` after one callback; 1 INSERT |
| R6 tenant T2 visibility | `tenant-v5-caught-up`; 0 primary lookups, 3 standby lookups |
| R6 ungranted projection (42501) | qualified; 1 denial |

The sentinel read 30 secret items into memory and found none in the held output (standard output and error, child output and failure text), and the output holds no PEM marker.

## postgres-04 rows P0–P6

P0, P2, P3, P4 and P6 passed in dev and in release. P1 and P5 are partial in both, with the reasons recorded in the result files.

| Row | Result in both profiles | Observation channel |
|---|---|---|
| P0 | Pass. The Task 2 TCP guards (configuration refuses every TCP form; the driver refuses a TCP host before libpq runs; `TcpBoundaryTests` in the policy checker) are present at `9786c9fd` and passed in the dev and release gates, whose `dune runtest` failed only on host-baseline family 1 (see [Engine unreachable](#engine-unreachable)). `lib/db/postgres.ml` and `lib/postgresql_driver/` are unchanged from the Task 6 base `1489d5c7` to `9786c9fd`, and still to the commit of this record. From the design start `72ace261`, `lib/db/postgres.ml` did change, in five grant and audit commits (`29f53f32`, `32b6fcb3`, `67ecc60c`, `c98c31cc`, `d1241b7d`); none touches a TCP, host, `sslmode` or URI-parsing line. | Source at the stage revision; `git diff`; the Full gate |
| P1 | **Partly observed** (Amendment 10, U-2). Three real sessions: app → Host B (v5 reader, `May_lag` through the router), Host B → Host A WAL (v4 relay) and Host B → Host A SQL guard read. Each showed TLSv1.3 and `TLS_AES_256_GCM_SHA384`, a client serial equal to the presented certificate's, an ML-DSA-65 leaf and issuers, and exactly one guard authorization line per admitted session. The mapped `session_user` (`qualification_replica`, `fw_wal_receiver`, `fw_guard_reader`) ran its permitted typed query, or `IDENTIFY_SYSTEM` and `START_REPLICATION` on the walsender. Client side, by stand-in: the helper released its Certificate, CertificateVerify, Finished and StartupMessage to an interposer that saw TLS 1.3, `TLS_AES_256_GCM_SHA384`, `MLKEM768`, `mldsa65` and ALPN `postgresql`. | Server: `pg_stat_ssl` (`pg_stat_replication` for WAL), the server log, x509 of the presented chain. Client: the interposer's `s_server -msg` transcript and output for the control |
| P2 | Pass. From the takeover address 172.30.249.11, Host A refused all 10 client presentations with no guard authorization and no business query. The same client with a valid certificate logged in and ran its pipelined query. Details below. | Raw `openssl s_client` outcome and `-msg`, and Host A's log, per session |
| P3 | Pass. The helper refused all 17 interposer presentations at 172.30.249.13 with zero client Certificate, zero CertificateVerify and no StartupMessage. The stall and the raw `N` reply were each closed at the helper deadline (5.0 s at the raw peer) and left no helper process and no directory. Details below. | Interposer `s_server -msg` transcript and output, or the raw peer's bytes; the probe's outcome; the app container's process list and directory |
| P4 | Pass. A Host A bundle aimed at Host B and a Host B bundle aimed at Host A were each refused during TLS (1 receipt, 1 TLS refusal, no login). The impostor that took over 172.30.249.11 while Host B was stopped and detached got no client proof. | Probe outcome; the target host's log; the interposer transcript |
| P5 | **Partial** (Amendment 10, U-1; Amendment 9 for the restated clauses). Rotation: a read admitted on generation 1 was still in flight when generation 2's activation returned (0.05 s after it started), was still active on its generation-1 backend in a one-query Host B check right after the takeover (0.001 s, on a `psql` session opened before it), and completed; new admissions used the renewed certificate. A 30 s read admitted on generation 2 ended by the reader's 2 s statement timeout, 2.0 s after generation 3's activation, and the retired backend closed. **The 5 s bound is not exercised.** Revoke through 3 left no backend and no helper directory. A restarted reader refused its revoked bundle with no receipt on Host B, then `restart-ready` for the next approved one. Host B's CRL refused the revoked leaf during TLS and admitted a renewed leaf. A lost COMMIT acknowledgment on Host A's co-located socket gave `Commit_unknown` after one callback and one INSERT. | Probe lines; Host B's `pg_stat_activity`, `pg_stat_ssl` and log; the app directory; Host A's log for the lost acknowledgment |
| P6 | Pass. A helper with a wrong digest was refused (exit 7) with no connection to Host B; an unmodified copy was admitted. The packer refused RSA server-CA, client-CA, client-certificate and client-key input and a non-canonical address with exit 1, `Generation file refused` and no output; ML-DSA input produced its digest and output. A hand-built bundle with a non-canonical address was refused with no connection; the same bundle with the canonical address was admitted. | Probe exit status and Host B's log; packer exit, streams and output file |

P2 cases (server-side matrix), each with no guard authorization and no statement:

| Case | Outcome | Host A / client alert |
|---|---|---|
| RSA client leaf | login refused | `28000 connection requires a valid client certificate`; the client sent an empty Certificate (Amendment 10, U-3) |
| RSA client CA | TLS refused | `certificate verify failed` / `handshake_failure` |
| extra RSA certificate in the presented list | TLS refused | `certificate verify failed` / `handshake_failure` |
| mixed ML-DSA-44 issuer | TLS refused | `certificate verify failed` / `handshake_failure` |
| expired leaf | TLS refused | `certificate verify failed` / `certificate_expired` |
| wrong EKU | TLS refused | `certificate verify failed` / `unsupported_certificate` |
| untrusted issuer | TLS refused | `certificate verify failed` / `unknown_ca` |
| missing client certificate | login refused | `28000 connection requires a valid client certificate` |
| unmapped DN | login refused | `28000 certificate authentication failed for user "fw_guard_reader"` |
| DN mapped to another role | login refused | the same `28000` reason |

P3 cases (client-side matrix), each with 0 client Certificate, 0 CertificateVerify and 0 StartupMessage:

| Case | Where it ended |
|---|---|
| RSA leaf | before ServerHello: server `no suitable signature algorithm` |
| TLS 1.2-only | before ServerHello: `unsupported protocol` |
| X25519-only | before ServerHello: `no suitable key share` |
| hybrid-only | before ServerHello: `no suitable key share` |
| wrong suite | before ServerHello: `no shared cipher` |
| RSA anchor, extra RSA certificate, mixed issuer, wrong DNS SAN, CN-only, expired, untrusted anchor, missing ALPN, 6-certificate chain | after the server's Certificate, CertificateVerify and Finished; the transcript ends with a fatal `decode_error` alert and no client flight |
| plaintext PostgreSQL | raw peer closed at 0.0 s |
| `N` to an SSLRequest | raw peer closed at the helper deadline, 5.0 s; no orphan |
| stall | raw peer closed at the helper deadline, 5.0 s; no orphan |

Receipts in the `postgres-04` step: Host A logged 19 TCP sessions (4 admitted, 7 refused in TLS, 8 refused at login) and Host B 25 (19 admitted, 2 refused in TLS, 5 refused at login). Every session was accounted for by its own log lines and came from an expected peer. The sentinel read 98 secret items, the interposer's keys included, and found none in the held output, and the output holds no PEM marker.

## Engine unreachable

"No container engine reachable" was shown only through a context name that does not exist (Amendment 11). With `FRAMEWORK_CONTAINER_CONTEXT=fw-no-such-context`, the alias ended `SKIPPED container-hosts: context_absent` in both profiles: exit 0 by default and exit 1 with `FRAMEWORK_CONTAINER_HOSTS=required`, and no step after preflight ran. The Full gate ran the same way. Colima was never stopped.

The Full gate was not green. On a fresh clone and a fresh `git archive` copy at `3bcdad95`, `dune build @all` passed in both profiles, as did the `pq_containers`, discovery and acceptance-consistency checks. `dune runtest --force` exited 1 in dev and in release, only because of the documented [host-baseline](host-baseline-2026-12-06.md) family 1: `test_crypto_pq` (`test/test_crypto_pq_cli.py`) fails with `FileNotFoundError: '/usr/lib/libcrypto.46.dylib'`, a macOS LibreSSL image that dyld maps into every process. It predates this work and is unrelated to the database path. The TCP guard tests of P0 passed. The user decided that statuses may change with this failure disclosed (spec Amendment 12a, U-2).

## Acceptance mapping

Item texts are those in `config/laravel-acceptance.json` at this record's commit.

### postgres-02

"Qualify primary/replica selection and read-after-write behavior, separate least-privilege credentials and tenant scoping for application reads and writes. Remote replicas require PostgreSQL TCP qualification."

| Clause | Rows | Status of those rows |
|---|---|---|
| primary/replica selection | R1, R8 | pass, dev and release |
| read-after-write behavior | R2, R3, R9 | pass, dev and release |
| separate least-privilege credentials | R4, R9 | pass, dev and release |
| tenant scoping for application reads and writes | R5 (writes on Host A's local socket), R6 (remote reads on Host B); remote tenant writes have no API and are out of scope (Amendment 12, Open question 8) | pass, dev and release |
| Remote replicas require PostgreSQL TCP qualification | R7, R10, and the P1 sessions app → Host B and Host B → Host A. The primary is reached only through a co-located socket (Amendment 8). | R7 and R10 pass; P1 is partly observed (see Limitations) |

Every R row passed in dev and release at `9786c9fd`. Under Amendment 12 (Open question 5), `postgres-02` may become `complete` only after an independent reviewer confirms this record. This record does not change the status.

### postgres-04

"Keep rejecting TCP at the framework boundary until a dedicated PostgreSQL adapter demonstrates the protected TLS profile in crypto-04. Establish real positive and negative handshake tests before exposing TCP configuration."

| Clause | Rows | Status of those rows |
|---|---|---|
| Keep rejecting TCP at the framework boundary | P0 | pass |
| a dedicated PostgreSQL adapter demonstrates the protected TLS profile | P1, P7 | P1 partly observed; P7 is the item-text decision, recorded in Amendment 12 (Open question 4) and applied to the item text only after review |
| real positive and negative handshake tests | P1–P6 | P2, P3, P4, P6 pass; P1 partly observed; P5 partial |

The adapter is the separately installed `framework-db-pq.operator` package (Amendment 12, Open question 4). `Postgres.Config`, the Kit and the default driver keep refusing TCP, and no change to them is planned. `postgres-04` stays `partial` (Amendment 12, Open question 5).

### crypto-04

The database path gains this evidence, on Linux arm64 containers only. Ingress, proxy and outbound paths are not covered. `crypto-04` stays `partial`. Both native OpenSSL prefixes still contain RSA and classical algorithms; the PQ-only behaviour shown here comes from configuration plus the guard and the helper, not from the absence of other algorithms.

## Limitations

- **One VM, not independent machines.** The hosts are containers in one colima VM on one Mac. They share a kernel, an engine, a disk and one operator, the fixture. Any VM-root actor can read every volume. Separate custody, a site firewall and physical independence are simulated or absent. None of this is mitigated; it is stated.
- **Linux arm64 only.** The native build asserts `aarch64`. Nothing was built or run on amd64.
- **No CI.** CI does not run the alias or build the stages. The evidence is two local runs.
- **Residual `noowners-socket`.** `~/.colima` links to `/Volumes/Example/colima`, a volume mounted with ownership disabled. The runs used `FRAMEWORK_CONTAINER_TRUST_NOOWNERS=1`, so the socket's owner and mode prove nothing, and another local user could have replaced the socket (Amendments 3 and 4).
- **P5: the 5 s bound is not exercised.** Every v5 reader session has a client deadline of `statement_timeout_ms / 1000 + 0.25` s (`lib/db/postgres.ml:337`), about 2.25 s with the runtime default. It ends every admitted read before the operator's 5 s retirement timer can. A regression that removed the 5 s retirement would still pass this control. Follow-up, not implemented: a reviewed `lib/` change that lets a qualification reader run with a statement timeout above 5 s.
- **P1 is partly observed.** Not observed on the three real sessions: the helper's own client-side post-handshake report (no such channel exists), a guard callback-hit counter (none exists), and `MLKEM768` and a fresh session. Stand-ins: the guard's authorization line, which the guard logs only after its verify callback accepted the chain, and the interposer control's negotiated parameters.
- **P2: RSA client leaf refused as a missing certificate.** Under Host A's mldsa65-only CertificateRequest the client sends an empty Certificate. The server's handling of an RSA leaf it actually receives is not exercised. The RSA client CA, extra RSA certificate and mixed ML-DSA-44 issuer cases all receive `handshake_failure`, so their causes are not told apart.
- **P3: five cases end before the helper's own checks.** RSA leaf, TLS 1.2-only, X25519-only, hybrid-only and wrong suite end at the interposer's negotiation, before ServerHello. They show zero client proof but do not exercise the helper's post-handshake checks. No case covers a peer that ignores negotiation, such as an unsolicited X25519 ServerHello. The raw `N` reply is not refused at once; the helper's deadline closes it.
- **Engine unreachable only via a missing context.** Colima itself was never stopped (Amendment 11).
- **No app → Host A TCP path.** Amendment 8: the primary path, the writer and tenant writes use Host A's co-located socket. R9's `--check-config` and `--authorized-read-only` are not run. Remote tenant writes are out of scope.
- **No live operator mutant for P5.** Removing the retirement grace period, for example, would need a `lib/` change.
- **Carried Task 7 minors** (alias robustness, none affecting the cited lines):
  - r-1: a step killed after the 180 s grace can leave labelled `fw-pq-hosts-*` objects, and `docs/postgresql.md` does not say so; they must be removed by label (`qualify.py` step bounds).
  - r-2: a second Ctrl-C during the grace wait can leave the step running, detached from the alias.
  - r-3: a failure removing an earlier result file at start ends in a traceback rather than `FAILED container-hosts: internal_error`. No stale PASS can result.
  - r-4: the unlink inside `crashed()` is untested; it duplicates the unlink at start.
  - r-5: an interrupt between writing the result and printing the final line leaves this run's own valid result with no final line.
- **Raw outputs are not committed.** The full alias outputs and result files were kept outside the repository. This record and [pq-postgres-private-docker](pq-postgres-private-docker.md) quote the lines they rely on. The independent reviewer cross-checked the quoted lines against those raw files.
- **R10 timeline and R4 grant options.** R10 compares Host B's received timeline with the fixture's, not Host A's checkpoint timeline. R4's grant-option check covers column-level grants, not table-level DELETE.

## Review

An independent reviewer, given this record and the code but not the plan's conclusions, checked every R and P row, the digests, versions and quoted lines against `artifacts.json`, the result files and the raw outputs, and ran the offline `pq_containers` tests. It found no critical issue. It asked for the R7 and Full-gate wording above (its findings I-1 and I-2) and for several smaller clarifications, which this record now carries. It recommended `postgres-02` `complete`, subject to the user's decisions, and `postgres-04` and `crypto-04` staying `partial`.

The user's decisions (spec Amendment 12a):

- U-1, "Accept (Recommended)": each admitted session's guard authorization line, written only after the server-side profile check on that session, satisfies R7's "every TCP session passes P1". `postgres-02` may become `complete`. `postgres-04` stays `partial`.
- U-2, "Yes, disclose it (Recommended)": statuses may change while `dune runtest` fails only on host-baseline family 1, as stated under [Engine unreachable](#engine-unreachable).

This record changes no status itself.
