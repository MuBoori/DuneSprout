<p align="center"><img src="docs/brand/dunesprout.png" width="280" alt="DuneSprout"></p>

# DuneSprout

A Laravel-inspired framework built with OCaml 5 and Eio, organized as separate packages with one default stack. Package names are working names. The architecture requires post-quantum cryptography by default and excludes RSA; see the [security amendment](docs/superpowers/specs/2026-12-03-post-quantum-security.md) for implemented controls and remaining qualification.

**Status: working development foundation.** The local account slice supports preprovisioned sign-in and sign-out. The PostgreSQL queue supports transactional submission, fenced claims, local effect receipts and pruning. Ordered chains advance after the preceding step settles. Batches run independent jobs and retain progress after member pruning. [Queue chains](docs/queue-chains.md) · [Job batches](docs/queue-batches.md) Optional browser registration verifies a new address before normal sign-in. A full ORM and broader Laravel functionality remain open. PostgreSQL repositories and migrations work against real database tests. See the [feature overview](docs/laravel-parity.md), [Laravel acceptance inventory](docs/laravel-acceptance.md), [machine-readable checklist](config/laravel-acceptance.json) and [security status](docs/security-status.md).

**Development only.** Production serving is disabled. The [release plan](docs/release-plan.md) tracks the open-source preview and production requirements.

## Start here

- [Build and run the demo](CONTRIBUTING.md#run-a-first-example) or read the [development guide](docs/development.md).
- [Contribute a change](CONTRIBUTING.md), read the [code of conduct](CODE_OF_CONDUCT.md) or [report a vulnerability privately](SECURITY.md).
- Check the [changelog](CHANGELOG.md) and [release plan](docs/release-plan.md).

Original code, docs and starter templates use [Apache-2.0](LICENSE).
See [third-party notices and generated application terms](THIRD_PARTY_NOTICES.md).

## Adding a protected page

For a generated authenticated app, follow the
[notes page](examples/owner_notes/owner_notes_browser.ml).
`Account_page.routes` binds a protected GET and its POST handlers to
the signed-in account. Add your module to `bootstrap/dune` and append
its routes to `private_pages` in `bootstrap/main.ml`. Discovery and the
running server use the same list.

Use the [repository example](examples/owner_notes/owner_notes.ml) to
scope queries to the verified recipient. Keep form decoding and rendering
in the browser module. See [PostgreSQL relationships](docs/postgresql.md#account-private-relationships)
for database integrity checks.

## Framework overview

Implemented now:

- Typed form and structured JSON request schemas reject unknown and duplicate fields. JSON supports nested records, arrays, tagged unions, and explicit admission bounds. [Structured JSON](docs/structured-json.md)
- Typed JSON:API resources use the framework's bounded encoder, with automatic ARM64 NEON string scanning and a scalar fallback. [JSON:API resources](docs/json-api.md) · [Encoder benchmarks and qualification](docs/verification/benchmark-json-neon-2026-12-05.md)
- [Typed translation functions from JSON](docs/localization.md) with an [English and Arabic Daybook example](examples/daybook/README.md).
- Opaque local URLs and compiled, escaped HTML views.
- Named typed endpoints, reviewed access checks and offline route discovery. Numeric GET routes support a checked positive 64-bit ID and typed reverse links.
- A loopback Eio HTTP server with bounded headers, bodies, connections, and cooperative request deadlines. Qualified public and account applications can serve on one through four domains. [Supported profiles and measurements](docs/verification/http-multicore-2026-12-05.md)
- A compiler-artifact checker for restricted APIs and unsafe compiler settings.
- Typed, parameterized PostgreSQL queries, bounded pooling, scoped transactions and authenticated keyset pagination.
- Checksummed, locked migrations with status, previews and batch/step rollback. Registered concurrent B-tree builds have separate durable intent and recovery commands. [Online index runbook](docs/postgresql.md#concurrent-b-tree-creation)
- Typed notes repositories, a migration generator and versioned JSON CLI output for agents. Generated applications publish their compiled conventions, workflow and OCaml examples with `docs --json`. [Developer discovery](docs/discovery.md)
- Opt-in local accounts with PostgreSQL-backed paired sessions, native forms and shared admission across replicas. [Account runbook](docs/accounts.md)
- Bounded ML-KEM-768 and ML-DSA-65 operations, authenticated envelopes, Argon2id passwords and random tokens. [Cryptography guide](docs/cryptography.md)
- Unit, compile-failure, policy, real HTTP and isolated PostgreSQL integration tests.

## Serve on multiple domains

For the demo or a qualified generated starter, pass `serve --http-domains 2` in development or test. The default of one keeps the original single-domain serving path. Counts 2–4 initialize local application stacks in sequence. A coordinator checks that the route manifests agree before opening one loopback listener. One global connection cap covers every worker, and each persistent connection stays on its accepting worker.

Custom bootstrap can use `Framework_http_bootstrap.run_workers_validated`. Construct mutable services, route bindings, the registry and any log sink inside each worker factory. A local request counter belongs to that worker. Use reviewed immutable inputs such as an asset snapshot or explicit synchronization for shared state. A closure over an unsynchronized global counter or a non-thread-safe shared sink violates the factory contract. Constructor ownership checks cannot inspect arbitrary closure captures. Per-worker caches can return different values. Cross-worker account sessions and quotas use PostgreSQL. Production HTTP ingress remains gated on qualified PQ transport enforcement. [Bootstrap interface](lib/http/framework_http_bootstrap.mli) · [Profile matrix and qualification](docs/verification/http-multicore-2026-12-05.md)

## Generate an application

From a trusted project parent directory with the installed framework stack:

```sh
framework-new sample-notes --preview --json
framework-new sample-notes
cd sample-notes
dune build @all
dune exec ./bootstrap/main.exe -- inspect --json
FRAMEWORK_ENV=development dune exec ./bootstrap/main.exe -- serve --port 8080
```

For a short integration reference, use `framework-new --guide queue --json`,
`framework-new --guide data --json` or `framework-new --guide web --json`.
These offline commands work without an application name and do not open the database.
In a fresh authenticated app, register a `Queue_native.job` in the native list
in `app/jobs/app_jobs.ml`. This wires the storage migration, typed
`App_jobs.dispatch`, and a bounded local `queue:work NAME VERSION` command.
Review the starter README for storage ordering, grant provisioning, retention
and worker limitations. The queue guide covers the transaction boundary.
Confirm actual registrations with the compiled application's `inspect --json`.
Generated AGENTS.md includes a compact jq projection of that manifest.

Before designing an authenticated recipient form, run `framework-new --check-recipient-form --json` to see the limits.
Check a proposed declaration with `framework-new --check-recipient-form --field title:64 --field stage:5 --json`.
[Form limits and pre-build checks](docs/application-skeleton.md#check-recipient-forms-before-compiling-an-application)

For local sign-in and private notes, preview `framework-new private-notes --authenticated --preview --json`.
Generate with `framework-new private-notes --authenticated` and follow the generated README to provision
the database roles and the first account. Add `--registration` to generate verified local enrollment
and a separate delivery worker. Follow the [registration runbook](docs/account-registration.md) for worker credentials and local capture. Add `--recovery` for local password reset with a separately configured capture worker. Add `--frontend` to an authenticated configuration for an editable same-origin browser client at `/notes-app`. All generated applications support offline `inspect --json` and
`verify --expect-migration-version VERSION --expect-checksum SHA256 --json`. [Application generator guide](docs/application-skeleton.md)

## Run in this checkout

The project-local opam root and switch are already installed here:

```sh
FRAMEWORK_ENV=development opam exec --root .opam-root --switch . -- dune exec framework-demo -- serve --port 8080
```

The listener accepts `development` and `test`. An unset environment or `production` returns exit 3; an empty or unknown value or invalid limits returns exit 2. A socket failure returns exit 5.

In another terminal:

```sh
curl http://127.0.0.1:8080/
curl http://127.0.0.1:8080/health
curl -i http://127.0.0.1:8080/private
```

The stock `/private` endpoint always returns `403`. The optional accounts profile uses the separate protected `/account` route. The listener requires the numeric loopback Host and actual bound port. Public GET handlers receive two unit arguments.

```sh
opam exec --root .opam-root --switch . -- dune runtest --force
opam exec --root .opam-root --switch . -- dune build --profile release @all
opam exec --root .opam-root --switch . -- dune exec framework-demo -- routes --json
```

For a new machine, see [development setup](docs/development.md). The demo is not ready for production deployment.

See [PostgreSQL setup and commands](docs/postgresql.md) and the [agent workflow guide](AGENTS.md). `framework-demo migrate --pretend --json` inspects live history without applying changes.

For offline development, run `framework-demo inspect --json` to get the linked application version. Use `schema --json` to list the linked JSON contracts and `schema db-show-v1 --json` to read one offline. Use `docs --app-version VERSION --json` on the same executable to read its conventions and examples. Run `verify --json` to execute those examples. [Developer commands](docs/discovery.md#versioned-local-documentation)

## Packages

| Package | Current responsibility |
| --- | --- |
| `framework-core` | Typed schemas and validated local URLs |
| `framework-text` | Optional bounded UTF-8 text and Unicode normalization. [Text guide](docs/text.md) |
| `framework-view` | Restricted TyXML rendering facade |
| `framework-http` | Typed route facade, restricted matcher and Eio development transport |
| `framework-policy` | Compiler-aware restriction checker |
| `framework-crypto` | Fixed local crypto profiles, opaque handles and bounded workers |
| `framework-db` | Typed query/schema builders, scoped PostgreSQL runtime |
| `framework-db-pq` | Optional operator-provisioned post-quantum PostgreSQL connector |
| `framework-db-vector` | Optional typed distance searches on approved pgvector installations |
| `framework-migrate` | Immutable manifests, history validation, locking and transactional DDL |
| `framework-queue` | Versioned job declarations, checked handler registration, and lease and retry state transitions |
| `framework-schedule` | Optional UTC intervals and named-zone daily schedules with transactional PostgreSQL queue dispatch and retained occurrence receipts. [Schedule guide](docs/scheduling.md) |
| `framework-schedule-example` | Installed `framework-scheduler` CLI with offline schedule discovery, guarded dispatch and a separate read-only recovery role. [Operator commands](docs/scheduling.md#installed-operator-example) |
| `framework-events` | Typed synchronous and after-commit publishers, ordered listener registration and scoped recording fakes |
| `framework-flags` | Optional typed PostgreSQL feature resolution, explicit in-memory tests and audited scoped overrides. [Feature flags](docs/feature-flags.md) |
| `framework-cache` | Optional scoped memory and PostgreSQL caches, atomic counters and owner-checked leases. [Cache guide](docs/cache.md) |
| `framework-account-registration` | Optional verified enrollment with separate registration and verification quotas and scoped mail delivery. [Registration guide](docs/account-registration.md) |
| `framework-account-recovery` | Optional browser password reset with single-use credentials, PostgreSQL admission limits and encrypted mail handoff. [Recovery storage and delivery](docs/account-recovery.md) |
| `framework-outbound` | Optional HTTPS client for compiled endpoints with ML-DSA-65 certificates. It refuses other servers, including today's public APIs. Partial. [Outbound guide](docs/outbound.md) |
| `framework-process` | Optional declarations of reviewed programs with typed arguments, a fixed environment and limits. Startup checks the operator's program files and the process guard, and `run` starts one program without a shell and ends what it started. Partial: it is no sandbox, and a run in production needs Linux, a reviewed command and a single-use operator grant. [Process guide](docs/processes.md) |
| `framework-mail` | Optional typed MIME composition, bounded test capture and scoped development sendmail adapter. [Mail guide](docs/mail.md) |
| `framework-notifications` | Scoped inbox, mark-read and sender capabilities for authenticated local PostgreSQL notifications. [Inbox runbook](docs/notifications.md) |
| `framework-auth` | Reviewed credential, admission, session, browser and bootstrap roles |
| `framework-kit` | Default stack, repositories, migration/generator/demo CLI |
| `framework-fixture-example` | Deterministic PostgreSQL factories and reviewed seed composition |
| `framework-versioned-example` | Example repository with typed optimistic updates |

The PostgreSQL stack includes typed model relationships, cursor and numbered pagination, and optional deterministic fixtures. Production network qualification for the post-quantum transport, broader authentication and additional queue drivers remain open. [Model relationships](docs/model-relations.md) · [PostgreSQL guide](docs/postgresql.md) · [Fixture example](docs/fixture-seeds.md) · [Acceptance matrix](docs/laravel-acceptance.md) · [Architecture](docs/superpowers/specs/2026-12-03-ocaml-full-stack-framework-design.md) · [Security contract](docs/superpowers/specs/2026-12-03-ocaml-framework-security-contract.md)

Laravel's [application skeleton](https://github.com/laravel/laravel) and [framework](https://github.com/laravel/framework) are references. This is an independent OCaml implementation; PHP packages and application source are not directly compatible.

JSON rendering supports [opt-in bounded size hints](docs/json-size-hints.md); existing entry points retain their 1 KiB default and exact function types.
