# Two certified PostgreSQL reader endpoints with physical replay

The private Eio staging composition exercised the existing Framework_db.Postgres.Read_router against two real, fsynced PostgreSQL 19.0 servers on December 5, 2026. A bounded helper opened a separately authenticated PQ connection for each selected endpoint. Each read returned the expected session and effective database role inside an actual read-only transaction. The qualified driver, TLS profile and disposal bounds are described in the [Eio driver qualification](pq-postgres-eio-2026-12-05.md) and [mutual authentication qualification](pq-postgres-mutual-2026-12-05.md).

| Application path | Required server DNS SAN | Required client subject | PostgreSQL login | Required recovery state |
| --- | --- | --- | --- | --- |
| Default or Fresh | primary.db.test | CN=framework-primary-reader | fw_primary_reader | Primary |
| Explicit May_lag | standby.db.test | CN=framework-standby-reader | fw_standby_reader | Standby |

The endpoints have distinct ML-DSA-65 server keys and leaves under a common test server authority. The shared authority makes a crossed but normally trusted SAN a meaningful control. Each reader has its own private key, client certificate, client authority, pinned loopback port, executable profile and private socket/credential directories. The two server guard builds accept their respective client root, DN, database and login. The Eio scope supplies only the read router to its callback. Its primary and standby witnesses are different abstract OCaml types. Both native and bytecode compilation refused swapped and duplicated witnesses. Collapsing the endpoint pair onto the same configuration was refused before the callback.

The fixture copied a physical base backup and ran streaming WAL replication under a separate replication-only login through an owner-only Unix socket. Only the two application-to-database connections used network PQ transport. No password or TCP replication path was configured. [Physical WAL transport prerequisites](pq-postgres-wal-transport-prerequisites.md) The primary and standby bind private fixture SQL endpoints on IPv4 loopback. The framework's installed TCP configuration stays closed. [PostgreSQL physical standby operation](https://www.postgresql.org/docs/19/warm-standby.html)

## Observations

| Control | Observed result |
| --- | --- |
| Pause and catch-up | The primary committed row 2 during a confirmed replay pause. The standby had received at least that commit LSN and was still behind it in replay. Fresh read row 2. May_lag returned absence and could read row 1. After replay resumed, May_lag read row 2. |
| Endpoint identity | Both candidate ports were deliberately crossed and their synthetic port bindings reprovisioned for the control. Both servers had valid chains under the shared server authority. Neither received an approved client path, authorized a login or saw the business query. A stock client targeting the proper SAN but offering the opposite reader certificate was refused during TLS by each server. |
| Role grants | Both roles had SELECT and lacked table mutation, schema creation, database creation, role creation, replication, RLS bypass and superuser privilege. Revoking the standby's SELECT caused an error on May_lag and the primary received no matching business query. |
| Lost read-only acknowledgment | An in-process fixture observer preserved the kernel-authorized application PID and parsed the authenticated primary's real COMMIT completion and idle ReadyForQuery. It withheld that acknowledgment. The framework returned Database, and the standby received no matching business statement. The observer limits frame and total bytes and records no arguments. |
| Endpoint loss | Stopping the standby left Fresh reads available. Losing the primary left explicit standby reads available while recovery continued. The failed route returned an error and server-side query evidence showed no retry on the other endpoint. Stopping both servers returned errors on both paths. |
| Warm promotion | The same Eio process kept both pools open through primary loss and physical standby promotion. Its next May_lag read returned Invalid_config. PostgreSQL logged the recovery-state query and never saw the business query on the promoted endpoint. The certified role's grants continued to deny mutation after promotion. |

The evidence applies to Darwin arm64, PostgreSQL 19.0 and both pinned OpenSSL 3.5.10 builds. Physical replication over a network, automated failover, local-standby trust distribution, key rotation and revocation remain separate deployment work. A promoted server needs fresh, explicitly provisioned primary authority before this routing profile can use it for Fresh operations. [PostgreSQL recovery status and controls](https://www.postgresql.org/docs/19/functions-admin.html#FUNCTIONS-RECOVERY-INFO)

## Independent integrated run

Release revision `1c6c211` passed the two-server fixture on Darwin arm64 with PostgreSQL 19.0. The paused standby returned the older result after receiving the primary commit and returned the new result after replay resumed. Server logs verified that a lost read-only COMMIT response and a denied standby grant caused no business query on the other endpoint. The warm router rejected the promoted standby before a business read. The bytecode and native compilers both rejected swapped or duplicated endpoint roles.

## Dedicated tenant reader qualification

The installed operator fixture also applies the production
`Schema.Tenant_v1.authority` and `Schema.Tenant_v1.protect` definitions to an
owned synthetic table. The two independently certified reader logins bind to
one durable tenant by PostgreSQL login name and role OID. Both receive only
the SELECT columns needed for the projection and policy. Neither receives
the private field, tenant-binding mutation privileges or grant options.
The fixture checks enabled and forced RLS and confirms an unrelated tenant's
row exists on both servers.

The router runs a bounded typed query with no tenant predicate to exercise
the server policy itself. A separate typed query explicitly requesting the
unrelated tenant returns no rows. A typed query requesting the ungranted
private field fails on each server. Subsequent permitted reads still return
only the scoped projection. The primary sees a newly committed scoped row
while the standby is paused below its commit fence. After replay, both see
that row and still exclude the unrelated tenant.

The owner then revokes both reader bindings in one primary transaction,
holds standby replay and confirms the receiver reached the revocation fence.
Fresh reads see no tenant rows. The standby still sees the same tenant's
previously authorized rows and continues to exclude the unrelated tenant.
After replay crosses the fence, both paths return no tenant rows. An
application requiring current authorization cannot use a potentially stale
standby result as proof of access.

Provision both reader identities for the same intended authorization scope.
The generic router checks endpoint role and recovery state. It cannot
establish that the deployment's SQL bindings represent the same tenant. This
qualification applies to the dedicated-login PostgreSQL policy in each
endpoint's read-only snapshot. The transactional `Postgres.Tenant` and
shared account-membership bridges use primary transactions and different
authority lifetimes. [Tenant policies](../tenant-postgresql.md) · [Installed probe](../../test/pq_postgres/router_tenant_checks.ml)

## Reproduction

Build the probe through the pinned switch and run one disposable primary/standby pair. The existing fixture uses real sync semantics for database writes and physical WAL replay.

```sh
dune build --profile release test/pq_postgres/driver_probe.exe
python3 -B test/pq_postgres/check_router_types.py --build-dir _build
python3 -B test/pq_postgres/routing_qualify.py \
  --pg-bindir "$QUALIFIED_SERVER_PREFIX/bin" \
  --openssl-prefix "$FRAMEWORK_OPENSSL_PREFIX" \
  --server-openssl-prefix "$SERVER_OPENSSL_PREFIX" \
  --eio-probe _build/default/test/pq_postgres/driver_probe.exe
```
