# Offline application discovery verification

**Qualified for the documented developer-discovery scope at code revision `97efde4d9cca20ce73edd90917fa83567e569d8a`.** Both task reviews and the whole-milestone review approved this source. Both full profiles and installed-consumer checks passed locally and on exact Linux archives. Three minor findings remain recorded after an automatically interrupted, unapplied fix wave. No production-readiness or full-framework parity claim follows.

This milestone adds `framework-demo inspect --json` for compiled routes, migrations and commands. Registration and inspection use the same typed declarations. Metadata describes operations and does not authorize their execution. The result advances the developer-facing AI-native workflow; runtime AI/MCP, authentication, queues and full Laravel parity remain separate work.

[Developer guide](../discovery.md) · [Binding design](../superpowers/specs/2026-12-04-offline-discovery-design.md) · Implementation plan (historical material omitted) · [Operation schema](../inspect-output-v1.schema.json)

## Evaluated revisions

| Scope | Base | Evaluated revision |
| --- | --- | --- |
| Typed command registry | `3c62f2650409ecf974717fa2a600e8c396107296` | `12f026ca5a9ed2e0c89faf6d37c134071999e103` |
| Offline inspector and schema | `12f026ca5a9ed2e0c89faf6d37c134071999e103` | `97efde4d9cca20ce73edd90917fa83567e569d8a` |
| Whole-milestone review | `cf0cf90e10c6116997fac9520212466eb0e4d879` | `d797b0cc3f96418361585cb2355e0cae293327c0` |
| Interrupted final fix wave | `d797b0cc3f96418361585cb2355e0cae293327c0` | Unapplied; baseline retained |

The whole review covers four commits and 22 files. Its head adds only the task-completion record to the tested inspector source. Both task reviews and the whole review approved the implementation without critical or important findings. The final review requested three minor improvements: bounded rejection of oversized descriptor lists, reuse of duplicate help/version subprocess results, and a valid minimal documentation example. The existing Caqti alert remains an attributed dependency limitation.

## Contracts and regression evidence

`Cli_command` keeps executable terms in private descriptors and immutable identity/metadata in a separate abstract context. Both real Cmdliner registration and sorted command metadata come from the same checked list. Name, version, count, duplicate and pretend/default validation return a closed error. The actual entrypoint rejects the complete registry before parsing with fixed stderr and exit 2. The metadata spelling is `effect_kind` in OCaml and `effect` in JSON. Selected handlers retain their original runtime guards; `--force` documentation now identifies the environment guard and separate operator authorization.

`Discovery.inspect` projects the same route registry and migration manifest used by the application, then emits one complete result. Routes share a pure encoder with the existing `routes` command. The CLI envelope remains version 1; the inspection manifest has its own version 1. The closed schema permits the current public GET and protected GET/HEAD vocabulary with safe-method CSRF metadata. POST/required-CSRF expansion needs an explicit version transition. The schema file has SHA-256 `395c2457fca149a2c7241b60af0a4be16a0c4fc59a0246c86e58fe115f699e22`.

The six descriptor tests use actual Cmdliner evaluation. They cover self-inclusion, unselected handlers, renamed execution and adjacent validation bounds. The thirteen discovery/schema methods use a distinct compiled fixture with different application identity, routes, migrations and commands. They exercise empty route/migration sets, lawful maxima of 256 routes, 1,024 migrations and 128 commands, and invalid route assembly without partial data. Three deliberately copied projections fail their corresponding independent assertions. A weakened regex anchor fails isolated trailing-newline controls, including fixed-width fields. The finite helper checks the published schema with search semantics, JSON numeric equality and boolean distinction; an independent Node probe checked the eight distinct expressions under ECMA-262. This is not general JSON Schema or metaschema qualification.

Existing route JSON and text remain byte-identical at 477 and 145 bytes. The production inspector emits the same 1,792-byte JSON from local workspace, installed Kit and Linux binaries, SHA-256 `7f003c4a116b513584defa00d1a7a2a8743401a58a6e8530bf7be86081345269`. The applied notes migration checksum remains `b4087817d0273c67fb92110a76970ddd13637623faee032fae724dfa2132bf52`.

## Local and Linux qualification

Each task ran both full builds, both forced full test profiles and both complete installed-consumer drivers on stable source, locally and on independent exact Linux archives. Full local commands use `PG_BINDIR="$PWD/.postgres/install/bin" opam exec --root .opam-root --switch . --` followed by `dune build @all`, `dune runtest --force`, their release equivalents, and `python3 test/test_http_consumer.py --profile PROFILE`. Linux uses separate fresh profile roots in the existing pinned switch.

| Revision | Enumerated cases per full profile | Additional Linux evidence |
| --- | --- | --- |
| `12f026c` | 206 Alcotest in 20 suites + 44 Python in four suites = 250 | 32 actual CLI receipts per profile; private CMI and installed Kit checks |
| `97efde4` | 206 Alcotest in 20 suites + 57 Python in five suites = 263 | Both focused discovery aliases; 48 CLI receipts per profile, including 16 hostile-framework/read-only-cwd probes |

Procedural drivers and standalone consumer checks are additional to these counts. The focused discovery alias contains six descriptor cases and thirteen discovery/schema methods, already included in the full totals. Each full profile uses seven owned PostgreSQL 15.20 clusters, and each consumer uses three. Independent Linux observers recorded all twenty fixtures per task, private Unix sockets and disabled TCP, and removal of every temporary root.

Both platforms use OCaml 5.5.2 and Dune 3.25.0. Linux qualification used aarch64 Debian 13.8, Linux 6.10.14, Python 3.13.5 and Eio POSIX 1.6, with existing Caqti 3.1.0 and native pins. Exact archives were checked for tracked bytes, file/directory modes and zero symlinks before and after execution. The isolated container retained UID 1000, seccomp, no-new-privileges, private cgroup, four CPUs, 4 GiB memory, a 512-process limit, no mounts and no published ports. Owned clusters, listeners and scratch roots were removed; the original container stopped at PID 0 with unchanged configuration.

| Source | Tracked files / directories | Source archive SHA-256 | Complete evidence index SHA-256 |
| --- | ---: | --- | --- |
| `12f026c` | 265 / 32 | `0e148ba09dc7c08a209e1fb18148ed992a3c30ef801b614cab4757a20b72f953` | `e1e8b8dd1cd5ff444c9800d9fddcd0c4f1c63c63fc2e28ccbfa874528d146a40` (116 entries) |
| `97efde4` | 272 / 32 | `75d1cc370f31c451f9b8c81276027e99e4ea4084eaebdb62a851e0e32fcd35ee` | `6776132902008842153a288256ed576cc6239227c43c84bf41fd64543396b8b8` (160 entries) |

All eight Task 2 installation manifests are byte-identical to their Task 1 counterparts in each Linux profile. The local manifests also match between tasks. Each staged Kit contains 27 regular files and the four existing demo-data CMIs. Private CLI helpers, test units and fixtures remain excluded. The existing three ordinary facades and installed owner sets are unchanged. Actual private CMIs, reviewed stanza/source hashes and pinned ELF dependencies are retained in the reports.

## Evidence attribution and limits

Task 1's initial missing-API, old-help and temporary invalid-executable outcomes were observed in the original transcript without separate saved streams. The later 63-invocation compatibility replay and four retained failing mutant case logs are attributed separately. The eager mutant failed the construction-time counter, not the help assertion. Task 2 retained its unknown-command baseline, missing-helper failure, actual compiled projection mutants, regex mutant and restored tests as distinct evidence. Its local evidence index contains 252 files; Task 1's contains 29.

Linux collection failures are retained: Task 1 corrected an absent Alcotest output directory and optional utility, and recovered the matrix process exit from the matching Docker event after a wrapper variable collision. Task 2 corrected private CMI filename case and ANSI-formatted assertion matching. These were collection retries on unchanged source and platform. The corrected checks passed; the reports do not describe every collector invocation as successful.

The offline guarantee begins after normal linked-library initialization. Bounded subprocesses with hostile framework settings and a read-only unrelated cwd produced unchanged output and measured filesystem state. Source review found no framework configuration/credential lookup, Eio runner, connection, listener, filesystem probe or shell invocation in the selected path. These checks do not establish OS process isolation or filesystem access-time invariance. Malformed `CAQTI_POOL_MAX_SIZE` can fail before Cmdliner; driver registration and pure compiled-migration checksum construction still occur at startup. The existing `caqti_unstable` alert remains visible in builds.

No native dependency, cryptographic provider or protocol authority changed. Production ingress and database TCP remain closed under the PQ-default/no-RSA requirement. Runtime agent execution, operator grants, application state, authentication/session/queue services and production readiness are not established by these metadata tests.

## Final fix and review

The single fix agent was stopped by an automatic safety filter reporting possible cybersecurity risk, without identifying the triggering action. This was an agent execution stop, not a reviewer finding that the framework has a security defect. The stopped work was not retried or transferred to another fixer.

Read-only inspection found three uncommitted edits. Existing receipts show both profile builds and both focused discovery aliases passed, along with development artifact checks and bounded standalone regression evidence. The final author report, remaining artifact checks, scoped review and Linux delta did not finish. These partial results are not a completed qualification.

The exact edited files and full patch were preserved before restoring only those three task-owned files to the approved head. The tracked tree was clean afterward. Patch SHA-256 is `d95b43b1b950cd084824ef62d29f9d913b90c5a78c51268dd240c0bd47a3e2ca`; its partial evidence index covers 147 files, SHA-256 `16a65d6ef72eaa46c7e146dbb167d66e9aa5c0b9377bbc4f818c948ca485fe7a`. No fix was committed or applied. Interruption and preservation record (private evidence omitted).

The accepted baseline therefore retains these Minor observations:

- The private command-count check scans its entire source-defined list. A cyclic list would hang; the shipping list is finite, reviewed and not supplied through CLI input.
- The discovery test repeats selected help/version subprocesses. Coverage passes, with avoidable process startups.
- The design's structural example shows an empty command list, which does not satisfy the published minimum-one constraint. The implementation, schema, actual typed fixture and twelve-command mapping agree on the valid contract.

The whole reviewer approved this baseline with no Critical or Important findings. The complete local/Linux matrix remains attributed to `97efde4`; no final-fix revision is claimed. The preserved patch and its probes must not be replayed as a continuation of the filtered work.

## Recorded rulings in order

The following decisions are copied verbatim in chronological order. Ruling 18 describes the planned narrow fix verification; the interruption in ruling 19 prevented a completed fix qualification.

1. continue the existing normal feature checkout with one tracked implementer — the user authorized sustained local development and pinned switch/native resources are already qualified here — costs disciplined source ownership; no integration or publication implied.

2. execute the promoted two-task plan without a routine permission menu — continuous-development authorization and the resolved independent builder question supply the needed direction — costs reversible engineering choices recorded here, with no user-only product decision outstanding.

3. derive immutable command metadata and real Cmdliner registration from the same checked descriptors — avoids a second drifting manifest while preserving deferred handlers — costs declared effects remaining metadata, not inferred effects or operator authorization.

4. qualify offline framework discovery after normal linked-library initialization and under hostile FRAMEWORK_* settings — existing Caqti parses CAQTI_POOL_MAX_SIZE at module initialization and compiled migrations calculate checksums through pure SQL construction — costs an explicit non-hermetic startup limitation, no silent environment sanitization or dependency patch.

5. publish a closed operation schema with a finite test-only standard-library validator and independent expected-content controls — no runtime or network dependency is needed for the bounded metadata shape — costs no claim of general JSON Schema/metaschema conformance; numeric equality, boolean distinction and search-regex/trailing-newline controls are required.

6. rename the new OCaml effect type, metadata field and constructor label to effect_kind while keeping JSON's effect key — the pinned5.5.2 compiler reserves effect, and ordinary source spelling is clearer for generated/user-authored code than raw escaped identifiers — costs updating the new private interface/design/Task2 projection before any consumers exist; no semantic/output change or untested older-compiler claim. Author's initial parserdiagnostic is a draft-interface correction, not the intended missingAPIRed. Rootamendsisolateddocs/brief, authoronlycode afterrefresh.

7. retain exact evidence attribution and accept the task review's source/retained-runtime corroboration for historical runs whose standalone streams were not saved — regenerating past states would produce new evidence rather than recover originals — costs a disclosed reproducibility limit for those initial RED/preparse probes; current stable gates and compatibility replay remain archived.

8. make the closed v1 route schema admit public GET and protected GET/HEAD, and require database_write for the nonempty pretend variant — these couplings reflect the actual typed constructors and checked descriptor invariant — costs an explicit manifest/schema version decision for any future new lawful vocabulary, already required for account POST/CSRF evolution. Require matched positive/negative controls; no new framework API.

9. keep hermetic startup outside this milestone and retain the documented linked-library initialization boundary — the selected framework path is pure and dependency startup was separately observed — costs discovery failing under malformed dependency or loader settings; no process-isolation guarantee is made.

10. retain effect enforcement, operator grants/audit and downstream agent instruction handling as unfinished AI-native work — this milestone supplies typed descriptive data and explicit authorization guidance, not an execution authority — costs requiring separate enforcement before an agent may perform effects; text serialization alone does not prevent prompt injection in a consuming agent.

11. qualify compiled declarations rather than live database or deployment state, while retaining all existing real PostgreSQL compatibility tests — inspection deliberately has no connection capability — costs using separately authorized database commands to learn applied migration or application state; unchanged transaction semantics retain their prior qualification rather than a new broad audit.

12. keep runtime AI/MCP, resource/job/package manifests, invocation schemas, docs retrieval and further generators in the remaining acceptance inventory — they have no implementation in this source range — costs an explicitly partial AI-native developer workflow until those later packages are built and tested.

13. retain prior browser qualification and continue separately into real authentication/session/queue services — current discovery reflects only the existing typed route vocabulary and the ignored Auth draft grants no runtime authority — costs a required versioned POST/CSRF schema transition and fresh service/browser qualification before those features are claimed.

14. qualify the finite test helper and published schema only against their supported assertions and expressions — independent typed fixtures and malformed-value controls cover this contract without adding a runtime validator — costs no claim of general JSON Schema, metaschema or arbitrary-schema conformance; future keywords require deliberate implementation and tests.

15. retain closed production ingress/database TCP and the unchanged PQ-default/no-RSA requirement — discovery changes no transport or provider authority, so its success cannot qualify those protocols — costs leaving production networking and full-framework readiness unclaimed until separately implemented and verified, without enabling RSA compatibility.

16. limit platform claims to the recorded local and exact Linux environments — only those compiler, dependency and platform combinations have retained execution evidence — costs additional qualification before claiming other architectures, operating systems or dependency versions.

17. retain the existing pinned Caqti unstable-API alert as a disclosed dependency limitation — both profiles passed and this discovery range does not change the driver call or dependency — costs continued API/dependency qualification and no warning-free-build claim; no new authority is granted.

18. limit final-fix requalification to both profile builds, the affected discovery controls, bounded regression and unchanged-output/package checks — the fix changes private count traversal, redundant test invocations and an explanatory example, while interfaces, dependencies, Dune/inventory, installed owners and database implementation stay unchanged — costs attributing the full PostgreSQL and consumer matrix to97efde4 rather than claiming a fresh full run at the final fix; exact source comparisons and focused Linux qualification must justify that boundary.

19. close the automatically interrupted final fix wave without retrying it, preserve its exact unapplied patch and partial evidence, and retain the reviewed baseline — the safety filter gave no specific triggering action and the broad review already approved that baseline — costs leaving three Minor findings unresolved and making no final-fix qualification claim; continued unrelated framework development does not authorize replay of the stopped work.

## Retained local records

Reports, raw receipts, exact archives, all controller rulings and the final ledger are preserved under `.audit/offline-discovery-final-review/` before removal of this plan's temporary SDD directory. These are local engineering records, not published release artifacts. Historical absolute SDD references inside byte-identical reports have indexed preserved copies.

Task 1 implementation (private evidence omitted) · Task 1 review (private evidence omitted) · Task 1 Linux (private evidence omitted)

Task 2 implementation (private evidence omitted) · Task 2 review (private evidence omitted) · Task 2 Linux (private evidence omitted) · Whole-milestone review (private evidence omitted)

Final ledger (private evidence omitted) · Preserved evidence index (private evidence omitted) · Verbatim rulings (private evidence omitted)
