<p align="center"><img src="docs/brand/dunesprout.png" width="280" alt="DuneSprout"></p>

# DuneSprout

**Write your data rules in OCaml. Keep them in force when AI writes the code.**

DuneSprout is a full-stack OCaml 5 and Eio framework. Declare that a ticket
and its project must belong to the same account. PostgreSQL then rejects
a cross-account link even if a developer or coding agent passes the wrong
project ID.

The [owner-scoped migration](docs/postgresql.md#account-private-relationships)
creates that constraint. Your application still has to authorize reads and
writes and take the account identity from the signed-in session.

> [!WARNING]
> **Development preview.** Use an isolated environment and test data only.
> Production serving is disabled. Our dependency audit flagged the pinned
> OpenSSL 3.5.10. The [clean Linux install](https://github.com/MuBoori/DuneSprout/actions/runs/52753618765)
> passed for the public preview. Full hosted verification and a dependency
> update remain open. See the [security status](docs/security-status.md)
> and [production roadmap](docs/release-plan.md).

With `framework-kit` installed, try the public starter in a trusted directory.

```sh
dsprout new my-app
cd my-app
FRAMEWORK_ENV=development dsprout serve
```

[Run the demo](CONTRIBUTING.md#run-a-first-example) · [Generate an app](#generate-an-application) · [Explore features](#features)

## Why DuneSprout?

### Give your coding agent a way to check its work

Run `dsprout context` to see the routes, migrations and jobs your app
actually compiled alongside a short API reference. Narrow the reference
with `dsprout context data` or `dsprout context queue`. After an edit,
`dsprout verify` checks development and release builds, tests, policies
and examples in one command. [Discovery works offline](docs/discovery.md)
without a runtime AI dependency.

In one [Service Desk trial](docs/benchmarks.md#ai-coding), a fresh agent
passed **40/40 checks** on its first submission. The evaluator tested
cross-account access, concurrent ticket closes and restart recovery on
PostgreSQL. See the [three-framework pilot](test/service_desk/README.md)
for first submissions and the limits of the comparison.

### Functional OCaml for changing requirements

An open ticket should never have a closing receipt. Express that rule once
in the type and every caller has to follow it.

```ocaml
type ticket = Open | Closed of { receipt_id : int }

let status = function
  | Open -> "Open"
  | Closed _ -> "Receipt ready"
```

Add a `Closing` state while a worker prepares the receipt and the
[framework build](dune) flags the missing case in `status`. You can test
this pure function without starting a server or database.

Our [typed workflow experiment](docs/typed-workflows.md) asks whether that
same rule can govern a button and the request behind it. Two tabs can still
read the same open ticket. A conditional database update decides which
request wins.

### Fast feedback and native execution

- **1.19 seconds** to [rebuild the native demo](docs/benchmarks.md#incremental-native-build)
  after a one-line controller edit, measured as the median of seven warm builds.
- **47,102 JSON requests per second** in a [local HTTP benchmark](docs/benchmarks.md#http-serving)
  with four OCaml domains and 32 clients. Both measurements used an Apple
  M1 Pro. Database-backed routes have different limits.

### Less application code to maintain

- **Spend less time wiring up jobs.** In an authenticated starter, register a
  [typed job](#generate-an-application) once. DuneSprout connects the storage
  migration, dispatch function and worker command. If the transaction rolls
  back, the job rolls back with it.
- **Keep data rules close to the schema.** One owner-scoped table
  declaration adds the owner reference and the key used by child tables.
  [PostgreSQL tests](test/test_migrations.ml) cover rejected inserts,
  reassignments and deletes.

### What the compiler catches

In [Daybook](examples/daybook/README.md), translators edit JSON. Developers
call an OCaml function generated from those files.

```ocaml
let duration locale = Lang.minutes locale ~count:5
```

The same call renders **5 minutes** in English and **٥ دقائق** in Arabic.
Pass `"5"` instead of the integer `5` and OCaml points to the call site.
Leave out a required Arabic plural form and the [catalog compiler](docs/localization.md)
stops the build. You can catch both mistakes before opening a browser.

## Features

| Area | What you can build |
| --- | --- |
| [Routing](docs/routing.md) | Define named endpoints with typed parameters, generate links and bind [protected pages](#adding-a-protected-page) to the signed-in account. |
| [Validation](docs/validation.md) | Decode forms and [nested JSON](docs/structured-json.md) into typed values. Reject unknown or duplicate fields before running domain rules. |
| [Views](docs/views.md) and [localization](docs/localization.md) | Compose escaped HTML with typed links. Compile JSON translations into OCaml functions, as in [Daybook’s English and Arabic UI](examples/daybook/README.md). |
| [Authentication](docs/accounts.md) | Add sign-in, sign-out, PostgreSQL-backed sessions and CSRF protection. Opt into [verified registration](docs/account-registration.md) and [account recovery storage](docs/account-recovery.md). |
| [PostgreSQL](docs/postgresql.md) | Use typed, parameterized queries, bounded connection pools, scoped transactions and keyset pagination. See how [owner-scoped notes](examples/owner_notes/owner_notes.ml) keep each account’s data separate. |
| [Migrations](docs/postgresql.md) | Generate migration source, preview changes, check status and roll back a step or batch. Checksums and locks guard execution. [Concurrent indexes](docs/postgresql.md#concurrent-b-tree-creation) have a separate recovery workflow. |
| [Background jobs](#generate-an-application) | Register a typed job once to wire storage, dispatch and a worker. Submit jobs transactionally, run [ordered chains](docs/queue-chains.md), track [batches](docs/queue-batches.md) or [schedule jobs](docs/scheduling.md) in UTC. |
| [Application services](docs/notifications.md) | Deliver notifications to a database inbox, [cache values](docs/cache.md) and manage files through [local storage](docs/local-storage.md). |
| [JSON APIs](docs/json-api.md) | Return typed JSON:API resources with bounded encoding and [ARM64 acceleration](docs/verification/benchmark-json-neon-2026-12-05.md) where available. |
| [HTTP server](#serve-on-multiple-domains) | Run a loopback server with limits on headers, bodies, connections and request time. Supported applications can use up to four OCaml domains. |
| [Developer and AI tools](docs/discovery.md) | Inspect compiled routes, migrations and command effects with `inspect --json`. Generated apps expose conventions and code examples through `docs --json`. Both work offline. |
| [Testing](docs/test-clients.md) | Exercise HTTP and console handlers, capture logs and fake queue dispatch. The framework also tests rejected programs, live HTTP requests and disposable PostgreSQL databases. |

### Security boundaries

The build checks compiled artifacts for restricted APIs and unsafe compiler
settings. The [cryptography package](docs/cryptography.md) supports Argon2id
password hashing, authenticated envelopes, ML-KEM-768 and ML-DSA-65.
The [transport policy](docs/superpowers/specs/2026-12-03-post-quantum-security.md)
requires post-quantum protection and excludes RSA. PostgreSQL TCP connections
remain disabled pending qualification. Use private Unix sockets for local development.

The [Laravel PHP 13.x inventory](docs/laravel-acceptance.md) tracks 60
subsystems. At the preview milestone 30 were partial, 30 were planned
and none met every completion criterion. See the [coverage guide](docs/laravel-parity.md)
and [machine-readable checklist](config/laravel-acceptance.json).

## Start here

- [Build and run the demo](CONTRIBUTING.md#run-a-first-example) or read the [development guide](docs/development.md).
- [Contribute a change](CONTRIBUTING.md), read the [code of conduct](CODE_OF_CONDUCT.md) or [report a vulnerability privately](SECURITY.md).
- Check the [changelog](CHANGELOG.md) and [production roadmap](docs/release-plan.md).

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

## Serve on multiple domains

Use `dsprout serve --http-domains 2` in a qualified starter or `framework-demo serve --http-domains 2` for the demo in development or test. The default of one keeps the original single-domain serving path. Counts 2–4 initialize local application stacks in sequence. A coordinator checks that the route manifests agree before opening one loopback listener. One global connection cap covers every worker, and each persistent connection stays on its accepting worker.

Custom bootstrap can use `Framework_http_bootstrap.run_workers_validated`. Construct mutable services, route bindings, the registry and any log sink inside each worker factory. A local request counter belongs to that worker. Use reviewed immutable inputs such as an asset snapshot or explicit synchronization for shared state. A closure over an unsynchronized global counter or a non-thread-safe shared sink violates the factory contract. Constructor ownership checks cannot inspect arbitrary closure captures. Per-worker caches can return different values. Cross-worker account sessions and quotas use PostgreSQL. Production HTTP ingress remains gated on qualified PQ transport enforcement. [Bootstrap interface](lib/http/framework_http_bootstrap.mli) · [Profile matrix and qualification](docs/verification/http-multicore-2026-12-05.md)

## Generate an application

Install `framework-kit` in your OCaml switch to get `dsprout`. Run
`dsprout new --help=plain` for starter options. From a trusted parent directory
you own, preview the files, create the app and try its registered commands.

```sh
dsprout new sample-notes --preview --json
dsprout new sample-notes
cd sample-notes
dsprout context
dsprout verify
FRAMEWORK_ENV=development dsprout serve --port 8080
```

Run project commands at the root of a reviewed app. DuneSprout checks
the pinned build inputs, builds the app and passes the command to its
compiled registry. Even command help can execute local project code.
See the [CLI guide](docs/application-skeleton.md#one-cli-for-project-commands)
for setup, compatibility and trust requirements.

| Task | Command |
| --- | --- |
| See the compiled routes, jobs and migrations | `dsprout inspect --json` |
| Review command permissions | `dsprout capabilities --json` |
| Build the app | `dsprout build` |
| Run the default profile checks | `dsprout test` |
| Force checks in both profiles | `dsprout verify` |
| Check migration status | `dsprout migrate:status --json` |
| Preview migrations | `dsprout migrate --pretend --json` |
| Apply approved migrations | `dsprout migrate` |
| Preview a job | `dsprout make:job:preview send_receipt --job-version 1 --json` |
| Create the job source | `dsprout make:job send_receipt --job-version 1` |

Database commands require [configured roles](docs/postgresql.md).
Review generated job source and register the handler before running it.
The CLI preserves `FRAMEWORK_ENV`. Leaving it unset selects production.

For a short integration reference, use `dsprout --guide queue --json`,
`dsprout --guide data --json` or `dsprout --guide web --json`.
These offline commands work without an application name and do not open the database.
In a fresh authenticated app, register a `Queue_native.job` in the native list
in `app/jobs/app_jobs.ml`. This wires the storage migration, typed
`App_jobs.dispatch`, and a bounded local `queue:work NAME VERSION` command.
Review the starter README for storage ordering, grant provisioning, retention
and worker limitations. The queue guide covers the transaction boundary.
Confirm registrations with `dsprout inspect --json`.

Before designing an authenticated recipient form, run `dsprout --check-recipient-form --json` to see the limits.
Check a proposed declaration with `dsprout --check-recipient-form --field title:64 --field stage:5 --json`.
[Form limits and pre-build checks](docs/application-skeleton.md#check-recipient-forms-before-compiling-an-application)

For local sign-in and private notes, preview `dsprout new private-notes --authenticated --preview --json`.
Generate with `dsprout new private-notes --authenticated` and follow the generated README to provision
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
