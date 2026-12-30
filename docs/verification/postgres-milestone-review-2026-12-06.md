# PostgreSQL milestone independent review, 2026-12-06

An independent reviewer read the milestone at `c55b67f` without running builds or tests. Pass/fail facts below come from the repository's recorded evidence, spot-checked against cited sources and tests. The controller separately confirmed the gate-count finding: `test/qualify_postgres.py` now runs 10 gates (the five database executables, the database CLI, receiver identifier conversion, opt-in retries, flags and physical replication), while `docs/postgresql.md` lists nine and the acceptance text records eight passing gates on 15.20–19.0. That record predates the current runner; no run of all 10 gates is recorded yet.

Status after review: `postgres-02` and `postgres-04` remain partial and are blocked on two independently provisioned, separately authorized PostgreSQL 19 hosts. The other nine PostgreSQL, query and migration items are supported by existing evidence. The milestone is not claimed complete.

## Bottom line

- None of the 11 items has a missing source or test path. I checked all 85 JSON evidence paths (`postgres` 20+55, `query` 11+21, `migrations` 10+14) and every one exists. The Markdown lists are strict subsets of the JSON lists.
- Item statuses match between `config/laravel-acceptance.json` and the checkboxes in `docs/laravel-acceptance.md`. `postgres-02` and `postgres-04` are partial; the other nine are complete. The handoff totals (35 complete / 46 partial / 78 planned, `docs/framework-handoff.md:17`) match the JSON exactly.
- I found no claim of production readiness or full Laravel parity. `README.md:73`, `docs/laravel-parity.md:5`, `docs/foundation-milestone.md:3` and `docs/verification/postgresql-2026-12-04.md:3` all disclaim both.
- Database TCP fails closed at two layers, and no RSA path is offered. See the PQ/RSA section.
- Both open items, `postgres-02` and `postgres-04`, are genuinely blocked on independently provisioned hosts. They also need a PostgreSQL 19 server with the operator guard, so a PostgreSQL 15.20-only machine cannot close them.
- The "complete" items are supported by real-database tests that run under `dune runtest`. Three caveats apply:
  - `query-04` relies on a manual alias that ran on PostgreSQL 19 only.
  - The server-version matrix is stale relative to the current runner.
  - Some "complete" checks are met under a narrow reading of Laravel's breadth. Examples: subqueries are correlated EXISTS/NOT EXISTS only, and grouping is grouped counts only.

## Per-item findings

Status meanings come from `config/laravel-acceptance.json` (`status_meanings`). "complete" means all checks meet the positive, negative, documentation and operational evidence rules.

### postgres-01: complete
- **Paths:** all present.
- **Evidence:**
  - Named role-typed bindings: `test/test_migrations.ml:737` `named_connections`.
  - Isolation: `test/test_postgres.ml:1180` `service_isolation` and `:1202` `runtime_isolation`.
  - Conflicts: `:1217` `concurrent_update_conflict` and `:1232` `commit_conflict`.
  - Retry rules: `test/transaction_retry/test_retry.py:62-203`. It covers a real deadlock (`:161-181`), serialization failure at COMMIT, a 3-attempt bound, and both outcomes of `commit_unknown` (`:97`, `:189`, `:199`).
  - After-commit dispatch and lost acknowledgment: `test/event_after_commit/test_confirmation.py:37-54`.
  - Pool shutdown: `test_postgres.ml:1019` `queued_pool_shutdown` and `:1038` `connecting_pool_shutdown`.
  - Lost commit without replay: `test_postgres.ml:909` `lost_commit`.
- **Contradictions:** none.

### postgres-02: partial
- **Paths:** all present.
- **Evidence:** substantial single-host evidence exists.
  - Routing: `test/replica/test_routing.py` plus `routing_fixture.ml`, in the runtest `routing` alias.
  - Tenant scoping: `test/tenant/test_tenant.py:256-265` and `test/shared_tenant/test_shared.py`.
  - PQ router and v5 reader: `test/pq_sql_server/private_bridge_*.py`. These are manual and need PostgreSQL 19 plus Linux namespaces.
- **What remains:** the check text itself says "Remote replicas require PostgreSQL TCP qualification". Docs consistently say real two-host qualification is open: `docs/laravel-acceptance.md:141` and `docs/verification/pq-postgres-private-pair-enrollment.md:441-444`.
- **Contradictions:** none in the status. The JSON `observed` blob (`config/laravel-acceptance.json:559`) mixes `postgres-02`, `postgres-04` and WAL evidence into one roughly 10 KB paragraph, which makes auditing hard.

### postgres-03: complete
- **Paths:** all present.
- **Evidence:**
  - Socket-directory permissions: `test/test_native_endpoint.ml:44` `private_directory_recheck`.
  - Ambient settings: `:67-80` (`PGHOSTADDR`, `PGPORT`, `PGOPTIONS`) and `:134` (service file).
  - Endpoint selection: `:28-42` `noncanonical_native_uri`.
  - Role and grant checks: `test_postgres.ml:755` `privileges`, `:1062` `warm_role_change` and `:1084` `runtime_role_membership`.
  - Cancellation: `:770` `exceptions_and_cancellation` and `:918` `blocked_query`.
  - Admission: `:838` `admission` and `:939` `waiter_timeout`.
  - Stalled native connect: `:1038`.
  - Server versions: `docs/verification/postgres-server-versions-2026-12-04.md`.
- **Weaknesses:**
  - **Stale version matrix.** `test/qualify_postgres.py:22-31` now runs 10 invocations; the feature-flags gate was added in `7a5c77f`.
  - **Gate counts disagree across docs:**
    - `docs/postgresql.md:194` says "nine gates".
    - JSON `observed` and `docs/laravel-acceptance.md:136` say "eight server compatibility gates".
    - The version record says eight at `9b66a11` and nine at `2f6e57e`.
  - **No full run on 15.20 or 19.0 at one revision.** No recorded run of the *current* runner covers all five versions. The nine-gate runs at `2f6e57e` and `fba03ce` covered 16.16, 17.12 and 18.7 only. PostgreSQL 19.0 has only the physical-pair or installed gate on record (`postgres-server-versions-2026-12-04.md:50-75`). PostgreSQL 15.20 is covered implicitly by `dune runtest`.
  - **"Cooperative timeout limits" and "load boundaries" have no explicit citation** in the item.

### postgres-04: partial
- **Paths:** all present.
- **Evidence:** handshake positives and negatives exist but are manual and PostgreSQL 19-only.
  - Positive: `test/pq_postgres/qualify.py:202`.
  - Mixed chain and RSA refusal: `test/pq_postgres/mutual_qualify.py:325`.
  - RSA server and conventional key exchange: `test/pq_postgres/wal_qualify.py:165,316-320`.
  - RSA CA and key refused by the generation packer: `test/pq_postgres/generation_qualify.py:38-40` and `generation_controls.py:220`.
  - None of these run under `dune runtest`. The `test/pq_postgres/dune` runtest rules cover only offline probe and config checks.
- **Contradictions:** none in the status. Ambiguity: the closing condition "before exposing TCP configuration" does not say whether closure means making the separate `framework-db-pq.operator` package the qualified TCP path, or changing `Postgres.Config`. The dependency `crypto-04` is also still partial.

### query-01: complete
- **Paths:** all present.
- **Evidence:**
  - Statement compilation: `test/test_query.ml`.
  - Aliases and joins: `test/read_union/union_fixture.ml:26-89`, covering union, union_all, inner and left joins, and NULL extension.
  - Correlated EXISTS and absence: `:102-124`.
  - Aggregates and groups: `test_postgres.ml:458` `aggregates`, `:504` `integer_aggregates` and `:685` `grouped_counts`.
  - Hostile values: `:143` `crud`.
  - JSONB: `test/db_jsonb/test_jsonb.py` plus `fixture.ml`.
  - Chunking: `test/keyset/fixture.ml:53,110`.
- **Caveat:** the API surface (`lib/db/query.mli:165-283`) is narrow:
  - Integer `sum` and `avg`, min/max, counts, `group_count` and `group_count_having`.
  - Correlated `select_related` as the only subquery form.
  - No general scalar or IN-subquery, and no derived tables.

  "Complete" is defensible only against this narrowed reading. No parity claim is made.

### query-02: complete
- **Paths:** all present.
- **Evidence:**
  - Bulk insert, upsert, update and delete: `test_postgres.ml:286` `bulk_upsert`, `:335` `batch_mutations` and `:1449-1455`.
  - Deterministic conflicts: `:859` `concurrent_upsert`.
  - Row locking: `:1472-1481` via `test/storage_lock_fixture.ml`.
  - Tenant scope through joins: `test/tenant/test_tenant.py:256-260` (same-table join allowed, cross-table join "invalid") and `test/shared_tenant/test_shared.py:289,400-401`.
- **Contradictions:** none.

### query-03: complete
- **Paths:** all present.
- **Evidence:**
  - Offset snapshot across a concurrent commit: `test/offset/test_offset.py:46-68`.
  - Empty or out-of-range pages and invalid input: `test/pagination_links/test_wire.py:103-113`.
  - Tampered or invalid cursors: `test/portable_keyset/test_wire.py:115-189`.
  - Ties: `test/offset/fixture.ml:14-34`.
  - Layout misuse: `test/keyset/fixture.ml:17-28`.
- **Contradictions:** none.

### query-04: complete
- **Paths:** all present.
- **Evidence:**
  - Full text: `test/full_text/test_search.py`, in runtest.
  - pgvector: `test/pgvector/test_vector.py` and `test_rollback.py`. These are in the `@test/pgvector/qualify` alias only (`test/pgvector/dune`), not in runtest and not in CI (`.github/workflows/ci.yml` has no pgvector step).
  - Vector qualification ran once, on Darwin arm64 with PostgreSQL 19.0 and pgvector 0.8.7 (`docs/postgresql-vector.md:25-32`).
- **Caveat:** "deployment qualification for backend extensions" holds for one server version only. A regression in vector code would not be caught by the default suite (except the unit `test_vector`, `test/dune:686`).

### migrations-01: complete
- **Paths:** all present.
- **Evidence:**
  - Renames: `test/test_migrations.ml:67`.
  - Composite unique constraints: `:347`.
  - Staged foreign keys: `:408`.
  - Composite references: `:789`.
  - DDL failure: `:543`.
  - Defaults and checks: `test/ddl_values/test_ddl.py`.
  - Foreign-key timing and actions: `test/fk_timing/`, `test/fk_actions/`.
  - Indexes: `test/typed_index/test_index.py`.
- **Contradictions:** none.

### migrations-02: complete
- **Paths:** all present.
- **Evidence:**
  - Rolling nullability: `test_migrations.ml:160`.
  - Locking: `:556`.
  - Drift and history: `:497`.
  - Separate legacy and current binaries with live roles: `test/migration_overlap/test_overlap.py:140`.
  - Online index under load: `test/concurrent_index/test_online.py:389`.
  - `commit_unknown` reconciliation: `test/migration_recovery/test_recovery.py:113,151`.
  - 129-migration snapshot: `test/migration_snapshot/test_bootstrap.py:235`.
- **Contradictions:** none.

### migrations-03: complete
- **Paths:** all present.
- **Evidence:** `test/factory/test_fixture.py:135` covers production guards, deterministic replay, concurrent convergence and lost acknowledgment. Also `test/factory/api_checks.ml`.
- **Contradictions:** none.

## PQ / RSA

- **TCP refused at configuration.** `lib/db/postgres.ml:47-49` rejects any host whose first character is not `/` with "post-quantum transport not qualified". `Config.create` (`postgres.ml:73-87`) maps this to `Error Invalid_config`. All public constructors (`postgres.mli:15-55`) go through `parse_uri`.
- **Driver refuses again.** `lib/postgresql_driver/framework_pg_driver.ml:172-178` rejects any non-`/` host, multihost lists, and authority host or port. It also forces `hostaddr=''`, a `/dev/null` passfile, `gssencmode=disable` and empty `options` (`:187-192`), and rejects `PGSERVICE` (`:181-182`).
- **Tests:**
  - `test/test_postgres.ml:49-55` covers localhost and `sslmode=verify-full` at example.com, giving `Invalid_config`.
  - `test/test_native_endpoint.ml:37-42` covers driver-level non-canonical hosts. This list has no TCP host literal; see local gaps.
- **RSA.** `git grep` finds no RSA path in `lib/`.
- **Opt-in network package.** `framework-db-pq.operator` is the only network path. It is separately installed and inventoried at `config/trusted-modules.md:225` and `lib/policy/policy.ml:11`. It pins the following:
  - TLS 1.3 only, `TLS_AES_256_GCM_SHA384`, group `MLKEM768`, sigalgs `mldsa65`, no early data and no tickets (`lib/db_pq/native/profile.c:123-144`).
  - Every certificate in both the verified chain and the presented chain must be ML-DSA-65 (SPKI, outer and TBS sig-alg), with chain length 1–5 (`lib/db_pq/native/cert_policy.h:7-40`, used at `mutual.c:108,150` and `profile.c:32,39,160-162`).
  - Post-handshake checks confirm group, cipher, peer signature type, no resumption and ALPN `postgresql` (`cert_policy.h:43-56`).
- **Note.** "Database TCP fails closed" (AGENTS.md) holds for the default Kit and `Postgres.Config`. The operator package does reach PostgreSQL over TCP via its helper. This is documented (`docs/postgresql.md:298`) but easy to misread.
- **Minor.** `sslmode` and `sslrootcert` are still allowlisted (`postgres.ml:21`, `framework_pg_driver.ml:162,191`) even though only Unix sockets are accepted and libpq 15.20 is built without TLS (`docs/postgresql.md:204`). The effect is fail-closed. **(speculative)** libpq rejects `verify-*` when SSL is not compiled in.

## (1) Blocked on external infrastructure

> **Later evidence (pointer only; this review is unchanged).** On 2026-12-07 the user replaced the two independently provisioned hosts with disposable containers. The container-host runs are recorded in [postgres-container-hosts-2026-12-20](postgres-container-hosts-2026-12-20.md): two PostgreSQL 19 containers, an application container and an interposer inside one colima VM on one Mac, not independent machines. That record changes no status; statuses change only after its independent review. Production deployment qualification on independently provisioned hosts stays a separate operator duty.

Both items below need two independently provisioned hosts. They also need PostgreSQL 19.0 with the reviewed server guard and the pinned OpenSSL 3.5.10. A PostgreSQL 15.20-only machine cannot produce this evidence.

### postgres-02
Run the installed `framework-pq-deployment-probe` across two independently provisioned hosts (`docs/verification/pq-postgres-deployment-probe.md:1-50,103-150`).

Evidence that would close it is a dated `docs/verification/` record containing:
- The source revision and the installed package digests.
- Separate operator custody of endpoint and role approvals, plus host inventory IDs (`pq-postgres-private-pair-enrollment.md:11-16`).
- Site firewall and HBA evidence.
- `--check-config` output.
- `--authorized-read-only` JSON outputs for `phase=paused` and `phase=caught_up` with the sampled fence.
- `--authorized-private-standby-read-only` outputs.
- The refusal controls: wrong approval, wrong role or OID, temporary column grant, overbroad HBA rule, revoked generation, and promoted endpoint on both existing and fresh sessions.
- Physical replication lineage verified out of band. The probe does not attest promotion, pairing, guard config or RLS (`deployment-probe.md:47`).

### postgres-04
On the same two-host deployment, record:
- A positive mutual-PQ SQL session: TLS 1.3, MLKEM768, ML-DSA-65 chain, observed at both ends.
- Negative controls over the real network: RSA leaf or CA, classical group such as X25519, wrong name, expired or untrusted chain, downgrade, and absent client certificate.
- Rotation, revocation and lost-acknowledgment behavior across the network.

Also required:
- `crypto-04` itself must progress.
- An explicit decision recorded in the item text: does closure mean the operator package is the qualified TCP path, or will `Postgres.Config` ever accept TCP?

## (2) Gaps closable locally (macOS, disposable PostgreSQL 15.20), ranked

1. **No automated integrity check for the acceptance inventory.**
   - Problem: nothing in `test/` validates JSON↔Markdown status and checkbox agreement, evidence path existence, or Markdown lists being a subset of JSON lists (`git grep laravel-acceptance` finds no consumers).
   - Fix: add `test/test_acceptance_inventory.py` to `test/dune` runtest. It should assert that paths exist, that `[x]` matches `complete`, that the counts match `docs/framework-handoff.md`, and that each "complete" item cites at least one test reachable from a runtest alias.
2. **Server-version gate counts are stale.**
   - Files: `docs/postgresql.md:194`, `docs/verification/postgres-server-versions-2026-12-04.md`, `config/laravel-acceptance.json:559`, `docs/laravel-acceptance.md:136`.
   - Fix: run `test/qualify_postgres.py --version 15.20 --bindir .postgres/install/bin` (all 10 invocations) in development and release at HEAD. Record the revision and correct "eight/nine" to the actual count. Repeat for 16.16 through 19.0 if those installs exist locally. Only 15.20 was visible in `.postgres/install`.
3. **No recorded release suite at HEAD.**
   - Files: `docs/framework-handoff.md:7` records only the development suite, at `92404e7e`. DB code is unchanged since (`lib/db`, `lib/migrate` and `lib/db_pq` were last touched before `92404e7e`).
   - Fix: run the four AGENTS.md commands at `c55b67f` and append the result to a dated verification record.
4. **TCP-refusal regression tests are thinner than the code.**
   - Files: `test/test_postgres.ml:49-55`, `test/test_native_endpoint.ml:37-42`.
   - Fix:
     - Add `postgresql:///db?host=127.0.0.1&user=u`, `postgresql://u@[::1]/db` and `?host=localhost` at the Config layer.
     - Add `("host",["127.0.0.1"])` and `("host",["localhost"])` to the driver `rejected` list.
     - Optionally assert that `sslmode=verify-full` with a socket host fails.
5. **`query-04` evidence depends on one manual PostgreSQL 19 run.**
   - Files: `test/pgvector/dune`, `docs/postgresql-vector.md:25`.
   - Fix: build the pinned pgvector 0.8.7 against a copy of the 15.20 prefix, run `dune build @test/pgvector/qualify @test/shared_tenant/pgvector --force`, and record it. Consider a CI job.
6. **Manual-only evidence is not labelled.**
   - Problem: `postgres` JSON `tests` mixes runtest tests with manual PostgreSQL 19 qualification scripts (`test/pq_postgres/qualify.py`, `mutual_qualify.py`, `wal_qualify.py`, `routing_qualify.py`, `driver_qualify.py`, `generation_qualify.py`) and non-tests (`bin/pq_deployment_probe/main.ml`, harness `test/with_postgres.py`).
   - Fix: split them into `tests` / `manual_qualification` / `harness` in `config/laravel-acceptance.json`, or annotate each with its alias.
7. **`postgres-03` sub-clauses are uncited.**
   - Problem: "cooperative timeout limits" and "load boundaries" have no explicit citation.
   - Fix: append links to `test_postgres.ml:838,918,939,1038` and the multicore DB benchmark (`docs/verification/benchmark-postgres-http-multicore-2026-12-05.md`) in the `docs/laravel-acceptance.md:142` item text.

## (3) Documentation inconsistencies

- **Gate count:** "eight" (JSON `observed`, `docs/laravel-acceptance.md:136`, `postgres-server-versions:13-15`), "nine" (`docs/postgresql.md:194`, `postgres-server-versions:50`), but 10 invocations in `test/qualify_postgres.py:22-31`.
- **"Milestone complete" vs "still needs verification":** `docs/verification/postgresql-2026-12-04.md:3` says the "scoped PostgreSQL repository/migration milestone is complete". `docs/framework-handoff.md:19` says "The PostgreSQL milestone still needs verification on two independently provisioned hosts". These refer to different scopes (the original scoped milestone vs the acceptance subsystem), but the shared name is confusing. Qualify one of them.
- **"Open checks are planned":** `docs/laravel-acceptance.md:5` says this, but open checks in this subsystem are "partial" (`postgres-02`/`04`). The clause "no subsystem is recorded as complete" is accurate at subsystem level.
- **Summary text diverges:** the Markdown postgres/query/migrations summaries (`docs/laravel-acceptance.md:136,153,168`) are shorter than and textually different from JSON `observed`. Example: the BIGINT→INTEGER rollback evidence appears only in JSON. Evidence lists in Markdown are subsets (postgres 8/20 sources and 13/55 tests). Nothing generates or checks either.
- **Stale trust-inventory row:** `config/trusted-modules.md:148` describes "test/pq_postgres native profiles, server_guard, driver_helper", but the installed native code now lives in `lib/db_pq/native` and `lib/db_pq_server`. Two different `server_guard.c` files exist (test 150 lines, lib 759 lines). The row reads as historical; reword or point it to the lib paths.
- **Misleading header guard:** `lib/db_pq/native/cert_policy.h:1` uses the guard `FRAMEWORK_TEST_PQ_CERT_POLICY_H` in a shipped library header. This is cosmetic but suggests test provenance.
- **Superseded plan scope:** `docs/superpowers/specs/2026-12-03-postgresql-design.md:7` says the milestone avoids "prematurely implementing relations", and `:15` says "Update returning is deferred". Later work added joins, relations (`lib/db/relation.mli`) and keyed batch mutations. The spec is dated and was accurate for its milestone, but it reads as current without a pointer to the acceptance inventory.
