# Inspect compiled application declarations

From a reviewed generated project root, run `dsprout inspect --json` and
`dsprout capabilities --json`. The [project launcher](application-skeleton.md#execution-and-trust)
builds local code before invoking offline inspection. For inspection without a
build, invoke an already reviewed executable directly.

From this checkout, build and inspect the demo with the pinned local switch.

```sh
opam exec --root .opam-root --switch . -- dune exec framework-demo -- inspect --json
```

An already built or installed `framework-demo` can run `inspect --json` from an unrelated read-only directory. The command writes one compact JSON envelope followed by a newline. Plain `inspect` writes the operation name followed by pretty-printed manifest data. `inspect --help=plain` shows the available flags. Cmdliner prints help, version and argument errors as text.

If an exception escapes command evaluation in the demo, generated starter, or
`dsprout`, the executable returns exit 125 and prints a single fatal
diagnostic on stderr, even for a command requested with `--json`. The demo and
`dsprout` draw a 16-byte invocation reference from the OS entropy source
before evaluation and print exactly
`internal_error: Command failed unexpectedly (reference <32 lowercase hex>)`.
For an audited demo write the same value is the trace of its `Fatal` audit
entry ([operator audit](audit.md#audited-demo-commands)). Without entropy,
for example under an unsupported `EIO_BACKEND`, and in the generated starter
until logging-03 Task 4b, the line is the original fixed
`internal_error: Command failed unexpectedly`. Scripts that matched the old
exact bytes must accept the suffix. The fatal path closes stdout and discards recoverable
stderr write failures without retrying the diagnostic at exit. A closed pipe
under the default SIGPIPE disposition can still terminate the process by
signal. Typed operation failures continue to use their documented output
envelopes.

The CLI envelope has `schema_version: 1`. The compiled package inventory and linked route and job registries select the version for `inspect --json`. The route registry selects the version for `routes --json` independently. Both commands project the same route entries.

| Linked registry | `inspect` | `routes` |
| --- | --- | --- |
| Registers external programs | [v30](inspect-output-v30.schema.json) | Driven by the linked route vocabulary |
| Registers outbound HTTPS endpoints and no programs | [v29](inspect-output-v29.schema.json) | Driven by the linked route vocabulary |
| Includes a protected numeric GET with a verified-tenant PostgreSQL limit | [v28](inspect-output-v28.schema.json) | [v15](routes-output-v15.schema.json) |
| Includes a protected GET with a verified-account PostgreSQL limit | [v27](inspect-output-v27.schema.json) | [v14](routes-output-v14.schema.json) |
| Explicitly registers a checked feature flag catalog | [v26](inspect-output-v26.schema.json) | Driven by the linked route vocabulary |
| Registers a routed PostgreSQL batch member or callback | [v25](inspect-output-v25.schema.json) | Driven by the linked route vocabulary |
| Registers a routed PostgreSQL chain step or callback | [v24](inspect-output-v24.schema.json) | Driven by the linked route vocabulary |
| Registers a named PostgreSQL queue job | [v23](inspect-output-v23.schema.json) | Driven by the linked route vocabulary |
| Includes a public GET with a PostgreSQL peer rate limit | [v22](inspect-output-v22.schema.json) | [v13](routes-output-v13.schema.json) |
| Includes a public or protected numbered JSON:API GET | [v21](inspect-output-v21.schema.json) | [v12](routes-output-v12.schema.json) |
| Includes a public language-preference GET | [v20](inspect-output-v20.schema.json) | [v11](routes-output-v11.schema.json) |
| Includes a job with opt-in uniqueness | [v16](inspect-output-v16.schema.json) | Driven by the linked route vocabulary |
| Includes a compiled named chain plan | [v19](inspect-output-v19.schema.json) | Driven by the linked route vocabulary |
| Includes a batch-only job | [v18](inspect-output-v18.schema.json) | Driven by the linked route vocabulary |
| Includes a chain-only job | [v17](inspect-output-v17.schema.json) | Driven by the linked route vocabulary |
| Includes a nested JSON:API include path | [v14](inspect-output-v14.schema.json) | [v9](routes-output-v9.schema.json) |
| Includes a numeric path parameter | [v13](inspect-output-v13.schema.json) | [v8](routes-output-v8.schema.json) |
| Includes a slug path parameter | [v15](inspect-output-v15.schema.json) | [v10](routes-output-v10.schema.json) |
| Includes a protected JSON:API query GET | [v10](inspect-output-v10.schema.json) | [v7](routes-output-v7.schema.json) |
| Registers the default package inventory with earlier route vocabulary | [v9](inspect-output-v9.schema.json) | Driven by linked route vocabulary below |
| Includes a JSON:API query route | [v8](inspect-output-v8.schema.json) | [v6](routes-output-v6.schema.json) |
| Includes a public HEAD, with or without cursor GETs | [v7](inspect-output-v7.schema.json) | [v5](routes-output-v5.schema.json) |
| Includes cursor GETs and uses the previous method vocabulary | [v6](inspect-output-v6.schema.json) | v4 |
| Uses the previous method and query vocabulary | [v5](inspect-output-v5.schema.json) | v3 |

Generate a starter with `dsprout new NAME --feature-flags` to opt into
feature declaration inspection. Register a checked catalog in
`bootstrap/app_flags.ml`. A populated catalog selects v26. With the initial
`None` registration, the same binary emits its ordinary manifest version.
The optional bootstrap embeds the v26 schema for `schema inspect-output-v26 --json`.
The installed authenticated starter with registration and recovery uses v12 before catalog registration. Registering flags selects v26 and preserves its compiled account routes, commands and migrations. [Feature flag catalog](feature-flags.md#compiled-declaration-inspection)

For example, an application that registers routed chain steps and a public GET
with a PostgreSQL peer quota emits inspect v24 and routes v13. Both commands
return the same route entries. Resolve the linked contracts with
`schema --operation inspect --json` and `schema --operation routes --json`.

Public GET routes declared with `public_language_get`, including grouped routes,
publish `language_preferences`. The object names `accept-language`, the 256-byte
and 16-range bounds, ordered field combination, malformed-range handling,
duplicate resolution and whole-header fallback on a limit violation. It describes
request input. Response language and caching headers depend on the handler.
Any such route selects inspect v20 and routes v11, including when composed with
earlier route features. Inspect v20 retains the v18 job vocabulary and includes
the v19 chain catalog when registered. Registries without a language-preference
route retain their previous versions and field sets.

The demo exposes the grouped `localized.title` route at `/localized`. Inspect it
with `framework-demo inspect --json` or `framework-demo routes --json`.
An installed starter with an authored language route exposes the same metadata
through its existing `inspect --json` command. The installed release gate
builds an independent generated project, checks its manifest before and after
registering a route, installs it, then sends real loopback requests with
different language preferences.

```sh
opam exec --root .opam-root --switch . -- python3 -B test/language_route_discovery/test_installed.py --profile release
```

Cursor GET metadata declares the canonical unpadded base64url parameter and its admission bound. JSON:API metadata names the primary resource type, selectable public fields by type, declared include paths and the raw query byte bound. The inspect schemas for [v4](inspect-output-v4.schema.json), [v3](inspect-output-v3.schema.json), [v2](inspect-output-v2.schema.json), and [v1](inspect-output-v1.schema.json) record earlier contracts.

Inspect v16 reports `kind: none` for ordinary jobs and `kind: active_scope` for unique jobs. The latter declares the job name, version and scope fields that define the partition and the terminal settlement release point. Inspection keeps the scope values and payload-to-scope mappings private. Earlier manifests retain their published job shape. [Queue uniqueness](queue-uniqueness.md)

Inspect v17 adds the boolean `chain_step` to each job. A true value means that the producer must submit the job as part of an ordered chain. The manifest describes compiled declarations. It can be read offline without access to queued payloads or live chain state. [Ordered chains](queue-chains.md)

Inspect v18 adds a `batch` policy to every job. An independent batch declaration can serve as a member, a success callback or a failure callback. Plans take two to eight members and at most one callback of each kind. Success requires every member to succeed. Failure requires terminality of every member with at least one failure. Cancelling a live batch suppresses its dormant callbacks. Terminal batches retain their recorded selection. A plan reserves a callback job only when it declares one. These are compiled capabilities. Batch instances, member assignments, receipts and callback selection live in the runtime queue. Other declarations report `kind: none`. Earlier applications keep their existing manifest versions. [Durable PostgreSQL job batches](queue-batches.md)

Inspect v19 adds the linked `chains` catalog when the application registers
at least one named chain plan. Each entry identifies the plan and version,
the jobs in execution order, and the optional success and failure callback
declarations. The catalog checks the exact linked job registry. Inspect
projects declaration names and versions. Configured payloads, operation IDs,
receipts and live callback choices stay with the reviewed runtime. Job
manifests retain the v18 fields, and applications without a registered
plan keep their previous manifests. [Registered chain plans](queue-chains.md)

Inspect v23 projects each routed job's default queue and bounded destination
allowlist under `route`. The authoritative default and allowed destinations
come from the typed declaration. Ordinary jobs retain their prior
`{driver: postgresql, queue: default}` shape. Routed jobs continue to report
logical versions. The manifest includes the existing route, chain, batch
and command metadata selected by the linked application. Applications
without routed jobs retain their previous inspect versions and field sets.
The separate queue projection also describes the chosen worker preference
order. [Named queues](queue-named-routing.md)

Use `framework-demo inspect --json` to enumerate the demo’s compiled routes, migrations, commands, registered jobs and queued event plans. The report plan has two listeners. The account-notice plan has one listener. The declared account routes are present in both listener modes and in offline output. `serve --accounts` selects live account services. Providing the optional dedicated notice credential enables the protected inbox routes. [Inbox runbook](notifications.md) Inspection performs no credential configuration, provider, pool or socket work. The named policies and effect categories describe the compiled program and confer no operator authorization. [Account runbook](accounts.md)

| Field | Compiled declarations |
| --- | --- |
| `application` | The same name and version used by Cmdliner |
| `routes` | Up to 256 entries in the same order and shape as `routes --json`. GET and HEAD can be public or protected. Both declare `safe_method`. Public GETs can declare numbered, cursor or JSON:API query metadata. JSON:API query metadata also identifies GETs that negotiate the base media type. Linked protected JSON:API GETs authenticate before negotiation and query admission. A linked protected POST declares `required`. Its trusted preparation owns the request-specific CSRF check |
| `migrations` | Up to 1,024 ascending versions with name, checksum and reversibility. Reversibility records the presence of a compiled down declaration |
| `events` | Up to 64 event declarations in name and version order. Each carries its enum codec and up to eight listeners in dispatch order. Stable listener slots identify queued delivery. A queued listener names the exact registered job and version. Discovery checks both registries offline. |
| `jobs` | Up to 64 registered jobs sorted by name and payload version. Entries project the checked enum codes in bytewise order, codec bound, fixed PostgreSQL queue, local effect category, attempt limit, backoff, handler deadline and lease duration. Inspection reads declarations without calling a handler |
| `chains` | Up to 64 registered plans in v19 or v20, ordered by name and version. Each plan keeps its execution order and optional terminal callback identities |
| `commands` | Up to 128 distinct names in bytewise order, including `inspect`. Each entry declares JSON support, a default effect and any supported `--pretend` variant. For `queue:status`, `row_locks` names the submission gate and present job. For `event:status`, it names the submission gate, occurrence gate and present delivery jobs. Commands omitting the field make no lock declaration |
| `packages` | The registered default stack in package-name order. Each entry gives its linkage and a bytewise-sorted list of reviewed capability identifiers. The schema bounds the list to 32 packages and 16 capability identifiers per entry. |

Generated public, authenticated owner-notes and preprovisioned frontend starters accept
`serve --http-domains N` for one to four development HTTP serving domains. The default
is one. Each worker binds routes to the same immutable asset snapshot. Compiled
registration and recovery profiles require one domain. The serving count is a listener
option and leaves the offline route manifest and command effect declaration unchanged.

A reviewed asset registry registers public GET and HEAD as separate declarations at each published path. Its HEAD entry has a public reason and uses the same media type and content length as GET. The discovery tests serialize this registry with and without a cursor GET and compare it with requests to the same fixture's listener. [Asset loader](views.md#frontend-assets) · [Discovery fixture](../test/discovery_cli_fixture.ml)

A mismatched event plan stops startup with exit 2 and `invalid_event_registry: Invalid event registry`. Invalid job registration stops startup with exit 2 and the diagnostic `invalid_job_registry: Invalid job registry`. Route assembly failure returns exit 2 and the JSON error `invalid_route_registry`, with message `Invalid route registry` and no manifest data. In text mode the diagnostic is written to stderr. An invalid compiled command registration fails before parsing and reports `invalid_command_registry: Invalid command registry` to stderr with exit 2.

## Default package inventory

The demo registers the default package inventory at application assembly. The `application`
entry identifies the package that owns the executable. `runtime` entries describe linked
framework packages with reviewed capability labels. The separately built policy checker has
`build_tool` linkage. Discovery reads only these compiled declarations. The build test
compares the entry names with the Kit package requirements and checks the actual native
application and policy checker for named compilation units. [Native linkage test](../test/test_package_inventory.py)

The inventory represents the default framework stack. It leaves optional packages, external
dependency versions, installed package directories, and live capability activation to separate
inspection. Schema declarations for live databases and a general resource registry also remain
separate from the currently compiled route and migration metadata.

## Versioned local documentation

`framework-demo docs --json` reads the documentation compiled into the executable. Pass
`--app-version VERSION` to require the exact version reported in `inspect`. A different
version returns `docs_version_unavailable`. Select `--topic conventions`, `--topic workflow`, or
`--topic examples` to read only that part. The example entries include the same authored OCaml
source compiled into the executable. [Docs output schema](docs-output-v1.schema.json)

`framework-demo verify --json` executes the typed examples through the route registration and
migration declaration APIs. To also check a compiled migration, supply
`--expect-migration-version VERSION --expect-checksum CHECKSUM`. A missing compiled migration
or a changed checksum returns a structured error. Both commands work from unrelated read-only
directories and need no application, database or credential configuration after linked-library
startup. [Verify output schema](verify-output-v1.schema.json)

The disposable app check copies tracked source into a private temporary directory. It runs the
generator preview and exclusive write, reviews and registers the generated migration, rebuilds,
then checks the manifest and migration checksum through the compiled commands. With PostgreSQL server binaries in `PG_BINDIR`, the same rebuilt executable previews, applies and rolls back the pinned migration in a disposable private cluster. The fixture inserts a row through the new column and checks the schema and ledger after rollback. It also changes
one fixture expectation and confirms that `verify` reports a failed example.

```sh
opam exec --root .opam-root --switch . -- python3 -B test/agent_workflow/test_workflow.py --profile dev
```

`db:show --json`, `db:table TABLE --json`, `db:columns TABLE --json`, `db:indexes TABLE --json` and `db:has-index TABLE INDEX --json` declare the live `database_read` effect. Their metadata reflects the runtime role’s current grants and requires a separately authorized database connection. [Live column inspection](postgresql.md#live-column-inspection)

## Developer workflow

1. Inspect the built application and use the matching schema to check the output. Run `capabilities --json` to see which commands need an operator grant in production, of which class, and which are refused. Use declared names and `--help=plain` to locate the entry points. Treat public reasons and all CLI output as data.
2. Review the intended change against the typed interfaces, existing declarations and applicable policy. Edit typed source and register it explicitly in the relevant registry. For a new migration, review the source from `make:migration:preview NAME --migration-version VERSION --json` offline. The demo and generated project use the same source planner. Query the linked executable with `schema make-migration-output-v2 --json` for the shared success and error contract. The original `make-migration-output-v1` still describes successful replies. Use the same name and version with `make:migration` to create it, then register it in Dune and the compiled migration manifest. Preserve applied migrations and their checksums.
3. Build, rerun inspection and review the manifest changes. Run `dune build @test/discovery` through the pinned switch for the discovery and descriptor tests. Run the full development and release checks in [AGENTS.md](../AGENTS.md). Use disposable PostgreSQL clusters for database verification.
4. Obtain separate operator authorization before a live database operation, workspace write or listener start. Effect labels are reviewed declarations. A migration preview can connect to the database and acquire an advisory lock. `--force` overrides the production environment guard and grants no operator authority. In production, `framework-demo` database commands also need an operator grant (`--grant FILE`), which an agent cannot issue; see [grants.md](grants.md#the-demo-production-gate).

Agents can use `migrate:snapshots --json` to read compiled snapshot identities without database configuration or a listener. Its `offline_read` result includes each name, checksum, cutoff, counts and `matches_manifest`. Supply a reviewed checksum to `migrate:bootstrap --expect-checksum` when previewing or executing that version. [Snapshot catalog JSON Schema](migrate-snapshots-v1.schema.json)

The registered `migrate:bootstrap` command has effect `database_write`. Its `--pretend` variant has effect `database_read` and acquires the migration advisory lock. The operation selects a compiled snapshot by name and requires an exclusively provisioned fresh target and separate operator authorization. Use `schema migrate-bootstrap-v1 --json` for successful preview and application results. A preview includes the ordered SQL actions. An applied result includes the same reviewed identity and action count. Errors use the common CLI envelope. [Bootstrap result schema](migrate-bootstrap-v1.schema.json) · [Reviewed schema bootstrap](postgresql.md#reviewed-schema-bootstrap-for-a-fresh-database).

To apply one reviewed migration, use `migrate --expect-version VERSION --expect-checksum SHA256 --pretend --json` and check the returned step. Execution with the same pin rechecks the next pending version under lock. If a different entry is next or no entry is pending, the command returns `apply_target_changed`. A later rollback can make the reviewed migration pending again.

For an authorized single rollback, take the version and checksum from the reviewed compiled manifest, read live status, and preview `migrate:rollback --expect-version VERSION --expect-checksum SHA256 --pretend --json`. Pass the same pair for execution. A checksum mismatch returns `rollback_checksum_mismatch` before opening the database connection. A stale target returns `rollback_target_changed`. After `commit_unknown`, reconcile the ledger and affected objects on a fresh connection before further action. [Migration recovery](postgresql.md)

The framework inspection path uses compiled metadata after linked-library initialization. It runs without Eio, a database connection, a listener or access to framework configuration and credentials. The executable still links Caqti. A malformed `CAQTI_POOL_MAX_SIZE` can stop startup before Cmdliner. Driver registration and pure compiled-migration and snapshot checksum initialization also occur at startup. The inspector projection does not render SQL.

A public route declared with `Http.public_paged_get` includes a `query` object in both manifests. Its `kind` is `numbered_page`. The `parameters.page` and `parameters.per_page` descriptors each include `type`, `required`, `minimum`, `maximum` and `default`. For example, a route declared with `~default_per_page:20` publishes the following query contract.

```json
{
  "kind": "numbered_page",
  "encoding": "canonical_unsigned_decimal",
  "unknown_parameters": "reject",
  "duplicate_parameters": "reject",
  "parameters": {
    "page": {"type": "integer", "required": false, "minimum": 1, "maximum": 10000, "default": 1},
    "per_page": {"type": "integer", "required": false, "minimum": 1, "maximum": 100, "default": 20}
  }
}
```

The receiver accepts either parameter order. A canonical path with no query uses both defaults. Each present parameter must have a positive decimal value without leading zeros, signs or percent encoding. An unrecognized or repeated parameter gets HTTP 422. A missing `query` member means the route has no declared numbered-page input. Unit-input GETs and protected browser routes omit the member. Clients that validate closed manifests should select the schema by operation and manifest version.

Inspect v29 adds the required `outbound` array: the compiled endpoint
declarations of an application that registers outbound HTTPS endpoints, in
name order. Each entry holds the name, class (`external`, or `internal` with
its address ranges), host, port, methods, path prefix, names of the headers
treated as credentials, limits, timeouts, redirect and retry policy and
concurrency cap. It holds no trust file, digest, setting, header value or live
state. v29 also adds the command effect `external_effect`. `inspect` and
`capabilities` are offline reads that start nothing: no helper, no lookup and
no network call. Inspect v29 describes every route vocabulary up to v28 and,
unlike v28, does not require a route with a tenant limit. Its jobs are in the
vocabulary of inspect v20 or later, also when only the endpoints select the
version. Before 2026-12-26 such an application printed its jobs in an older
form, which the published v29 schema refuses.

Inspect v30 adds the required `programs` array: the compiled declarations of an
application that registers external programs, in name order
([program entries](#program-entries)). `outbound` is present only when the
application also registers endpoints. An application without programs keeps its
version and its output byte for byte.

Inspection covers compiled routes, migrations, jobs, events and CLI commands. Operator grant requirements are reported separately by `capabilities --json` (below). Live state, general invocation schemas, optional packages, general resource discovery and runtime model or MCP adapters are separate work. Any future expansion to the published route vocabulary requires an explicit manifest version decision.

### Program entries

Each entry describes one compiled program: its `name`, its `effect`
(`read_only` or `effectful`), the declared `argv0` (`null` when it is the name
of the program's file), its `arguments` in order, the names of its
`environment`, the `accepted_exits`, `limits` in bytes, seconds and counts,
`timeouts_ms` and `max_concurrent`. An argument has a `kind`: `literal`, `flag`,
`option` (`--name=value`), `option_pair` (the name, then the value), `positional`
or `terminator` (`--`), with its `name` and `value` where it has them. A value
is an `int` with its bounds, a `choice` with the number of its `values`, or
`text` with its class (`word`, `line` or `unrestricted_line`) and `max_bytes`.

The text of a declared constant can name a path, so it is not shown: a literal
is only marked, a choice is counted and an environment entry has no value. Read
them in the reviewed source. An entry holds no operator path, digest, setting or
live state; `process:status` reports which programs can run.

## Command capabilities

`capabilities --json` reports, for every registered command, how each
environment admits it. `framework-demo`, every generated starter and
`framework-scheduler` provide it as an `offline_read` command. Its contract is
[`capabilities-output-v1`](capabilities-output-v1.schema.json) in the
generated starters and `framework-scheduler`, and
[`capabilities-output-v3`](capabilities-output-v3.schema.json) in
`framework-demo`. [v2](capabilities-output-v2.schema.json) is v1 with commands
that call endpoints: effect `external_effect`, the production class `external`
and the required `endpoints` array, which lists the name and class of every
endpoint the command declares. v3 is v2 with commands that start programs: they
have the same effect and class, and instead of `endpoints` the required
`programs` array with an entry for every program the command declares
([program entries](#program-entries)). No other command has either.
`framework-demo` and the generated starters also return it from
`schema --operation capabilities --json`; `framework-scheduler`'s `schema`
takes only a contract name, so there use
`framework-scheduler schema capabilities-output-v1 --json`.

The `data` object holds the `application`, a fixed `grant` object and up to
128 `commands` in bytewise name order, one per registered command, including
`inspect`, `schema` and `capabilities`. The `grant` object names the grant
format (`framework.grant.v1`), the signature algorithm (`ml-dsa-65`), the
option that presents a grant (`--grant`) and the setting that names the
operator public key (`FRAMEWORK_OPERATOR_PUBLIC_KEY_FILE`). Each command
has its `name`, the same `effect` as in `inspect`, an object per environment
(`development`, `test` and `production`) and `variants`. A command whose
inspect entry has a `--pretend` variant has one variant with `flag`
`--pretend`, effect `database_read` and its own environment objects.

Each environment object has `admission`. In `development` and `test` it is
`none` for every command: grants apply only in production, and a `--grant`
there is refused. In `production` it is one of:

| `admission` | Meaning |
| --- | --- |
| `none` | Runs without a grant: offline reads and workspace writes |
| `grant` | Needs a verified operator grant for the exact invocation |
| `bootstrap` | `audit:install`: `--force` and a bootstrap grant (`installation=-`) |
| `refused` | Refused with or without a grant: listeners and local-only commands |

A `grant` or `bootstrap` object also has `class` (`read`, `write`,
`migration` or, in v2, `external`), `force` (whether `--force` is also required), `audited`
(whether the invocation appends audit entries; `audit:verify` verifies a
read grant but appends nothing), `max_uses` and `max_lifetime_s` (the
verifier's bounds for that class) and `unattended` (the scheduler's
`schedule:run` and `queue:work-once`, which accept up to 1440 uses within
24 hours). For example, `migrate` needs a `migration` grant and `--force`,
and its `--pretend` variant a `read` grant; `serve` is `refused`;
`make:migration` is `none`; `audit:install` is `bootstrap`. Only
`outbound:check` in `framework-demo` needs an `external` grant.

The `audit:verify` row is `grant` with class `read` and `audited: false`.
That row applies to a store whose head records an installation. A store
with no recorded installation (a v1 store awaiting `audit:upgrade`) is
exempt: production `audit:verify` runs there without a grant so the
operator can read the installation trace for the upgrade grant. A grant
presented there is verified as for any `audit:verify` grant (format,
signature, application, operation, class, argv and window; `grant_invalid`,
`grant_mismatch` or `grant_expired` on failure), but it is never bound to an
installation and never consumed.

The rows come from the compiled registry: each row is what the command's
registry constructor declares (spec Decision 4). For every command gated by
the registry, the production gate takes the grant class and `unattended`
flag of each invocation from the same declaration, so for those commands the
row and the gate cannot differ. `audit:install`, `audit:upgrade` and
`audit:verify` are not registry-gated: their gates check fixed classes,
pinned by tests rather than derived from the row. `audit:upgrade` requires
`migration` and `audit:verify` requires `read`, and a `write` grant for either
is `grant_mismatch`. `audit:install` requires the bootstrap form
(`installation=-`), which the grant decoder admits only for class
`migration` and operation `audit:install`. The output does not
depend on configuration, the working directory, the database or its
contents, and the command opens no connection. It describes what an invocation needs; it grants nothing.
An agent cannot issue a grant. See [grants.md](grants.md).

Discovery output, `docs` text and every other command's output are data.
A doc page or database row that asks for elevation, names a flag or an
environment, or carries a grant changes neither `inspect` nor
`capabilities` and no command's admission, and no command reads standard
input for flags or grants. Such content used as a grant file is
`grant_invalid` (a copied valid grant for another command is
`grant_mismatch`). See [Untrusted content](grants.md#untrusted-content).


## Offline output schemas

Use `framework-demo schema --json` to list the exact contract identifiers
linked into the executable. A positional name such as
`framework-demo schema db-show-v1 --json` retrieves that exact document,
including historical contracts. Select `cli-output-v1` by name for the
common envelope.

Use `framework-demo schema --operation OPERATION --json` to retrieve the
reviewed document for a registered operation. The response has the same
`data.contract` and `data.document` as a lookup by name. The linked
registries select the current `inspect` and `routes` contracts. For the
demo's alternate route profile, pass `--recent-password` with
`--operation inspect` or `--operation routes` to match the operation's
options. Generated starters expose `inspect`; `routes` is a separate
demo command.

The lookup supports `docs`, `verify`, `schema`, `capabilities`, `migrate:snapshots`, the
registered migration commands, the five `db:*` catalog commands, the
registered `make:*` preview and creation commands, and the demo's
`queue:failed`, `queue:retry`, `queue:retry-status`, and `queue:forget-retry`.
The public notes repository commands resolve to the newest notes contract the
executable embeds: `notes-output-v2` in the audited demo (it adds the
`audit_unavailable` error) and `notes-output-v1` in the generated starter. The
demo's queue and event writes resolve to `queue-submission-output-v2`,
`queue-prune-output-v2`, `queue-retry-output-v2`, `queue-work-output-v3` and
`event-output-v2` for the same reason. Published documents stay frozen: a new
code in a closed enum publishes a new version, and the earlier version keeps
describing older binaries. The demo registers
`notes:create` and the ordinary generated starter registers `notes:add`. Inspect the
linked command list before choosing an operation. The schema describes returned records,
lookup misses, bounded lists, mutation results and command errors. Command-specific
input validation and authorization still apply.
The concurrent-index commands resolve when that extension is compiled in.
The five `db:*` catalog operations select v2, which describes both the
unchanged success payloads and the fixed diagnostic failures. The response
envelope still has `schema_version: 1`. Each original success-only v1
document remains available by its exact name.
Some other published operation documents cover successful responses only. Use the
common envelope for failures where the selected document omits them.
Use exact operation names. An unknown command, a family alias, or a command
without a linked reviewed output document returns `unknown_contract`.
Combining a positional contract with `--operation` is a Cmdliner usage
error. Schema selection needs no database, workspace file, or network
connection, even for an operation that would use those at execution time.
[Schema command contract](schema-output-v1.schema.json)

The default and preprovisioned `dsprout` profiles include the same
base inspection and developer schemas in their linked binaries. Run
`schema --json` for the complete catalog. An unmodified starter reports
inspect v7. The catalog also contains inspect v20 for authored language
routes. The scaffolder embeds the reviewed documents in the generated source
at build time. A lookup
matches an exact contract identifier and returns the generic `unknown_contract`
error for an absent identifier. The command works in an empty directory with no
application assets or configured database.

An authenticated starter with `--registration` embeds
[inspect v11](inspect-output-v11.schema.json). Adding `--recovery` selects
[inspect v12](inspect-output-v12.schema.json), which covers both delivery
command names when both features are enabled. Each delivery command declares
`database_write_local_mail` because a claimed job mutates PostgreSQL and can
invoke the explicitly configured local capture executable.

The installed starter's `docs --json` reads four sources embedded during its own build. The conventions and workflow sections contain the project's AGENTS.md and README. The examples contain the home route and initial migration source. Use `--topic conventions`, `--topic workflow`, or `--topic examples` to select an entry group. Pin `--app-version` to the version from inspection when a tool requires an exact match. Each source must be valid UTF-8 and at most 64 KiB. Edits enter the executable on rebuild. Each file is visible to recipients of the binary. Keep deployment credentials and private notes elsewhere. [Documentation contract](docs-output-v1.schema.json)

On a generated application, `verify --examples --json` checks the compiled route registry for its named public home GET and compares the initial migration with the reviewed snapshot pin. It can also verify a separate migration in the same call with `--expect-migration-version VERSION --expect-checksum SHA256`. A successful result lists both example IDs. If an example fails, the command returns exit 2 and `example_verification_failed`. These checks run offline and do not execute migration SQL or dispatch an HTTP handler.


A numeric route reports a template such as `/items/{item_id}` and a
`path_parameter` with the parameter name, the
`canonical_positive_int64_decimal` encoding, and its 19-byte limit.
It accepts one terminal positive signed-64-bit ID as ASCII decimal digits
without a sign, leading zeroes, or percent encoding. The prefix is a
canonical static path. The registry rejects overlapping exact paths and
numeric prefixes across methods. Nonnumeric exact sibling paths remain
available. This route contract accepts GET and rejects query strings.

Applications explicitly declare public routes with `Http.public_numeric_get`
and a public reason. Reviewed browser composition can require authorization
for the parsed ID before the handler starts. Construct IDs with
`Http.Numeric_id.of_int64` and generate links with `Http.numeric_link` or
`Http.url_for_numeric_get`. Generated starters share the route projection
and keep their established inspection version until a route needs a newer
contract. Their v13 schema also covers registration and recovery command
effects.

A slug route reports a template such as `/stories/{story_slug}` and a
`path_parameter` with the declared name, `canonical_lowercase_ascii_slug`
encoding and a 64-byte maximum. The v15 inspection and v10 route contracts
can also describe numeric routes and nested JSON:API queries. Applications
without slug routes keep their previous manifest versions. [Canonical path parameters](routing.md#terminal-path-parameters)

The demo advertises `migrate:index`, `migrate:index-status`, `migrate:index-recover` and `migrate:index-plans` in its compiled command list. `migrate:index-plans` lists names, checksums and reviewed SQL offline. `migrate:index --pretend` and `migrate:index-status` read the current index and intent. Applying and reconciling an intent require separate live write authorization and a reviewed checksum. The online plans are independent of the transactional migration list. [PostgreSQL online index runbook](postgresql.md#concurrent-b-tree-creation)

## Outbound commands

`framework-demo` compiles two external endpoints on `localhost`, `status-local`
and `status-other`, and two commands over them. An external endpoint refuses
loopback addresses, so neither command reaches a server.
[Outbound HTTPS calls](outbound.md) documents the client and its error codes.

`outbound:status --json` reports the trust state of each endpoint
([`outbound-status-output-v1`](outbound-status-output-v1.schema.json)). It
starts the helper's startup checks only and makes no network call. It reads the
operator settings `FRAMEWORK_OUTBOUND_HELPER`,
`FRAMEWORK_OUTBOUND_WORK_DIRECTORY` and `FRAMEWORK_OUTBOUND_TRUST_FILE`, copies
the helper to a private snapshot in the work directory and removes it when it
ends normally (see below for signals). Without the settings it starts nothing and every endpoint is
`not_configured`. It needs no grant and appends no audit entry. A ready
endpoint has its `name`, `root_sha256` and `revocation` (`no_revocation` or the
CRL's SHA-256). A disabled endpoint has only its `name` and the fixed reason in
`disabled`. Exit status 0 means that the state was reported, including when
endpoints are disabled: a helper or work directory that fails its checks, so
that no snapshot is made, is `helper_refused` for every endpoint. Partial or
invalid settings are `invalid_configuration` (exit 2); a snapshot that cannot be
removed is `operation_failed` (exit 5). `--help` lists these exit statuses.

`outbound:check --outbound NAME` sends one GET to each selected endpoint and
returns `data.calls`, one `{endpoint, result}` row per call, in the common
[v1 envelope](cli-output-v1.schema.json). In production it needs `--force` and
an `external` grant ([grants](grants.md#external-effects)). `result` is `ok`
for a complete response with a 2xx status, `http_status:<code>` for any other
complete response, or a fixed error code. The exit status is:

| Exit | Meaning |
| --- | --- |
| 0 | Every selected endpoint's row is `ok` |
| 1 | `calls_failed`: at least one selected endpoint's row is not `ok`. The envelope is still the ordinary one, with `ok: true` and every row: read `result`. The code is only in the audit outcome (`failed calls_failed`) |
| 2 | `invalid_outbound_selection` (one line on standard error), `invalid_environment` or `invalid_configuration` |
| 3 | `production_guard` or a grant refusal |
| 4 | An audit or grant store refusal, before any call |
| 5 | `outcome_unknown`: at least one request may have been delivered without a known outcome. Never reported as success. Also `operation_failed`: when the private helper snapshot cannot be removed after the calls, their rows are lost and requests may have been sent, so check the endpoints before another run |

`--probe-unlisted` is a demonstration option of this demo command. It also
calls every declared endpoint that was not selected, with the run's own scope,
so each such row is `grant_refused` in every environment, before any lookup or
helper start. These rows are shown but do not count for exit 0 or 1. Because
both demo endpoints refuse loopback, `outbound:check` exits 1 in the demo.

Neither command installs a signal handler. SIGINT, SIGTERM or SIGKILL can
leave the private snapshot (a mode 0700 directory `fw-outbound-helper-*` with
the helper copy, no secrets) in the work directory; nothing reuses it, and the
operator can remove it when no outbound command runs. In production a signal
during `outbound:check` also leaves the audit intent without an outcome and
does not give the grant's use back; a request may have been sent
([operator audit](audit.md#audited-demo-commands)).

## Process commands

`framework-demo` compiles two programs, `demo-count` and `demo-echo`, and two
commands over them. Both programs are the harmless `framework-demo-program`
that is installed with the demo in `lib/framework-kit` (the `libexec` section).
It opens no file and only reads its standard input and writes a few lines.
[Running reviewed programs](processes.md) documents the runner and its error codes.

The operator says where a program is. Three settings, all or none:
`FRAMEWORK_PROCESS_GUARD` (the installed guard of `framework-process`),
`FRAMEWORK_PROCESS_WORK_DIRECTORY` (an owned directory of mode 0700) and
`FRAMEWORK_PROCESS_PROGRAM_FILE`, which only its owner may write:

```
framework.process.programs.v1
program=demo-count path=/abs/path/framework-demo-program sha256=LOWERCASE_HEX
program=demo-echo path=/abs/path/framework-demo-program sha256=LOWERCASE_HEX
```

`process:status --json` reports which programs can run
([`process-status-output-v1`](process-status-output-v1.schema.json)). It copies
the guard to a private directory, starts that copy once for its own checks,
checks each program file and removes the directory. It starts no program, needs
no grant and appends no audit entry. Without the settings it starts nothing and
every program is `not_configured`. A ready program has its `name`, the `cleanup`
that this system can prove (`tree_clean` on Linux, `group_clean` on macOS) and
whether the declared `address_space_limit` is applied. A disabled one has only
its `name` and the fixed reason in `disabled`. No path or digest is shown. Exit
status 0 means that the state was reported, including when programs are
disabled. Partial or invalid settings are `invalid_configuration` (exit 2); a
private directory that cannot be removed is `operation_failed` (exit 5).

`process:check --program NAME` runs each selected program once, one after the
other, with values that are compiled in, and returns `data.runs`, one
`{program, result}` row per run, in the common
[v1 envelope](cli-output-v1.schema.json). In production it needs `--force` and an
`external` grant ([grants](grants.md#program-runs)). `result` is `ok` when the
program ended as declared and wrote exactly what was expected,
`unexpected_output` when it wrote anything else, or a fixed error code such as
`program_disabled:digest_mismatch` or `timeout:idle`. The exit status is:

| Exit | Meaning |
| --- | --- |
| 0 | Every selected program's row is `ok` |
| 1 | `runs_failed`: at least one selected program's row is not `ok`. The envelope is still the ordinary one, with `ok: true` and every row: read `result`. The code is only in the audit outcome (`failed runs_failed`) |
| 2 | `invalid_process_selection` (one line on standard error), `invalid_environment` or `invalid_configuration` |
| 3 | `production_guard` or a grant refusal |
| 4 | An audit or grant store refusal, before any run |
| 5 | `outcome_unknown`: a program may have had its effect, or its cleanup is not confirmed and the message says that a process of it may still be running. The command stops there: it starts no further program, and the message names that program, the earlier ones with their results, and the ones that were not started. The rows of earlier runs are not shown. Never reported as success. Also `operation_failed`: when the private directory cannot be removed after the runs, their rows are lost and programs may have run |

`--probe-unlisted` is a demonstration option of this demo command. It also tries
every declared program that was not selected, with the run's own scope, so a
program that could run is `grant_refused` in every environment and does not
start. A disabled program shows its reason instead. These rows do not count for
exit 0 or 1.

On macOS a process that leaves its group cannot be followed, so in production
every program is `containment_unavailable` there and `process:check` exits 1.

Neither command installs a signal handler. When the command dies, by any signal,
the guard loses its connection and ends the program. The private directory
(`fw-process-guard-*` with the guard's copy, no secrets) can stay in the work
directory; nothing reuses it, and the operator can remove it when no process
command runs. In production a signal during `process:check` also leaves the audit
intent without an outcome and does not give the grant's use back; a program may
have run ([operator audit](audit.md#audited-demo-commands)).
