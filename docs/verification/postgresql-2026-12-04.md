# PostgreSQL milestone verification — 2026-12-04

The scoped PostgreSQL repository/migration milestone is complete on the local development branch. Here "complete" covers only this record's local scope: the repository and migration work verified on one macOS host. It does not mark the `postgres` acceptance subsystem complete. `postgres-02` and `postgres-04` remain partial until real two-host qualification is recorded. See [blocked two-host evidence](postgres-milestone-review-2026-12-06.md#1-blocked-on-external-infrastructure) in the 2026-12-06 milestone review. Full Laravel parity, authentication, queues and production/PQ transport qualification remain open. The fresh whole-branch review covered `ff1a904..4e8d1d9`; its critical/important findings were addressed in one regression-driven fix wave, without a second review.

## Evidence

The final matrix passed on macOS with OCaml 5.5.2, Eio 1.6, PostgreSQL/libpq 15.20 and project-local OpenSSL 3.5.10. It includes 21 PostgreSQL adapter cases, 12 migration cases, 9 native endpoint cases, 5 legacy scalar cases, plus query, repository, CLI, HTTP, policy and negative-compilation coverage. No database suite was skipped. Remote CI and additional platforms have not run in this session.

Nine additional adapter regressions failed against the committed pre-fix snapshot and all original twelve passed; current twenty-one pass. Query descriptors, native defaults/NULL decoding, ledger privileges/history and fixture isolation have separate RED/GREEN evidence. Checksums below bind the final implementation/test/build source set. The declaration-level query types do not prove the live schema or authorization policy.

```text
Verification commands (all exited 0), from the repository root:

export PG_BINDIR="$PWD/.postgres/install/bin"
opam exec --root .opam-root --switch . -- dune build --build-dir /tmp/framework-native-review-build @all
opam exec --root .opam-root --switch . -- dune runtest --build-dir /tmp/framework-native-review-build --force
opam exec --root .opam-root --switch . -- dune build --build-dir /tmp/framework-native-review-build --profile release @all
opam exec --root .opam-root --switch . -- dune runtest --build-dir /tmp/framework-native-review-build --profile release --force

Implementation, test, and build input digest (start and finish):
99de37f7a3df32644e189bc613f2ed7301511553622d3ce547db950a012dcd0d

Scope: git ls-files -z --cached --others --exclude-standard, deduplicated and sorted
by encoded path, filtered to dune/dune-project and .ml/.mli/.py/.opam/.sh/.c/.h/.json.
SHA-256 input for each file: encoded repository-relative path, NUL, raw SHA-256
content digest (or encoded link target for symlinks), NUL. The broader repository
fingerprint moved from 543a91e9da337a411d73e264a1da223c3ef6c0032199bd98c84277c404b7c562
 to 9239395163978cf16d68e05dbe37cb6f2b94b550f469fddd7a6bc9071c00ce7a while docs were edited.
```

After this matrix, the documentation-only Laravel acceptance JSON was amended to describe the TCP gate accurately and checked for Markdown/JSON consistency; implementation, test and build files did not change. The recorded fingerprint includes that inventory at its test-time revision.

The driver vendoring patch was replayed and reproduced both driver files byte for byte. The audit result and native dependency limitations are in [the dependency audit](../dependency-audit.md).

## Rulings carried forward

- Continue on the existing clean dedicated feature branch — the user authorized the next subsystem and the checkout has no unrelated work — concurrent unrelated edits would require isolation.
- Existing architecture plus explicit continuation supplies implementation authorization — apply planning/TDD natively without another approval round — routine decisions remain documented and full security contract remains binding.
- Use typed query/schema builders instead of a raw SQL escape hatch — it removes runtime SQL interpolation and transaction-control migration risks — complex SQL/nontransactional DDL remain later capabilities.
- Initially support transactional migrations only with an explicit compiled manifest — gives reviewable schema operations and atomic ledger updates — generator requires manifest registration and nontransactional DDL cannot yet run.
- Use phantom runtime/migration configuration and session roles, plus a small Eio-owned bounded pool — prevents runtime DDL and avoids Caqti pool release/cancellation ambiguity — pool lifecycle becomes framework-maintained code with integration coverage.
- Qualify a narrowly vendored Caqti 3.1.0 PostgreSQL driver with no automatic reconnect/retry, synchronous close on cancellation, and nonblocking connection start — upstream retries/cleanup cannot satisfy commit uncertainty and cancellation contracts — future upstream upgrades require reviewing this patch and native dependencies remain trusted.
- User requests AI-native architecture; add JSON CLI output and an agent workflow guide now, and specify generated discovery/MCP/runtime-AI contracts in architecture — keeps the database milestone useful to agents without an unrequested LLM dependency — wider agent integrations remain future work.
- Put the ledger in framework_internal with exclusive migration-role ownership — public-schema default DML grants must not permit runtime mutation of history — deployment must reserve this schema and preserve its ACL; unsafe grants fail startup/migrations.
- Replace the outdated local PostgreSQL/libpq test dependency with a workspace-local 15.20 build and enforce dated server-version minimums — 15.14 is behind public security fixes — version floors need recurring maintenance and unknown major versions require an explicit update; system PostgreSQL remains unchanged.
- User now requires default PQ cryptography and excludes RSA — disable current database TCP before connection because sslmode=verify-full cannot attest PQ negotiation/no-RSA chains — remote databases remain unavailable until the new transport qualification milestone; private local IPC remains supported.
- User now authorizes cheaper-model delegation — use Sol for independent query, migration and native review fixes with explicit file ownership; root integrates lifecycle changes — risks from concurrent edits require stable-source full-matrix verification.
- Reuse the final agent-run full dev/release matrix instead of redundantly invoking task-done after passing checks — developer instruction prohibits unmotivated repeat tests; stable implementation/test/build digest 99de37f7a3df32644e189bc613f2ed7301511553622d3ce547db950a012dcd0d proves attribution — later implementation changes invalidate this evidence.
- Complete end-to-end PQ, full Laravel breadth and release qualification in subsequent milestones — current TCP remains disabled and product status remains development — incomplete features must not be represented as delivered.
- Grants changing during an active operation and Unix socket ownership remain operator responsibilities — checkout validation closes the warm admission gap, transaction-time authorization belongs to later resource policies — a privileged concurrent operator can still change database semantics.
- Native memory safety, remote CI and additional platform qualification remain explicit evidence gaps — local suites qualify macOS and linked native versions only — other platforms and native defects remain unproven.
- Private driver scheme resolves independent driver registry collision — ordinary PostgreSQL schemes are not registered by the vendored adapter — dependency updates must preserve this separation.

## Deferred minors

- Bound repeated conjunction and ordering term construction beyond unique-parameter caps.
- Add exact cross-directory Dune registration recipe for generated migrations.
- Driver conversion source differs from upstream only by the Dune line directive; clarify its provenance wording.
