# Generate a typed OCaml application

`framework-kit` installs `dsprout`. Existing scripts can keep calling
`framework-new`, which runs the same generator. Run it from a project parent
directory you own that other users cannot write. It accepts a lowercase
application slug of at most 40 ASCII characters, with single hyphens between
segments. The destination is one fresh child of that directory.

```sh
dsprout new sample-notes --preview --json
dsprout new sample-notes --json
cd sample-notes
dsprout context
dsprout verify
FRAMEWORK_ENV=development dsprout serve --port 8080
```

Every starter includes the framework's [Apache 2.0 license](../LICENSE)
and a [scope note](../bin/scaffold_licensing.md) under `LICENSES/`.
Installing the generated package copies both to
`share/APP_PACKAGE/LICENSES/`, outside the public asset directory.
The generator leaves the choice of license for your own code to you.

Preview returns every relative path and its exact content in lexical order.
Both modes support the schema-version 1 JSON envelope. Argument parser errors,
version and help use Cmdliner's ordinary output. The generator reserves the
directory exclusively, starts with private permissions, creates every file
exclusively, and publishes a zero-byte `.framework-generated` marker last.
Existing files, directories and symbolic links cause a conflict. On interruption
the incomplete directory remains at the reserved path. Inspect or move it aside
before running the generator again. A complete directory still requires a
fresh target for future generation.

## One CLI for project commands

Use the installed `dsprout` in the same switch as the framework packages,
`framework-policy` and Dune. Put the verb first. Run `dsprout --help=plain`
for launcher options and `dsprout new --help=plain` for generator options.
These commands, `dsprout --guide TOPIC` and `dsprout --check-recipient-form`
do not build the application.

From the **trusted project root**, run any registered command after
`dsprout`. For example, `dsprout migrate --help=plain` shows the options
compiled into this particular application. The launcher never searches
parent directories. The following commands have special handling.

| Invocation | Behavior |
| --- | --- |
| `dsprout new NAME` | Generate a fresh child directory, even for a name such as `serve`. |
| `dsprout list` | Display the app’s compiled command help. |
| `dsprout list --json` | Return the existing `inspect --json` envelope. |
| `dsprout context [TOPIC] [--json]` | Show a compact compiled registry and API guide. |
| `dsprout verify [--json]` | Run fresh dev and release checks with a short result. |
| `dsprout build` | Build the generated project’s `@all` target. |
| `dsprout test` | Run `@verify`, including tests, policy checks and compiled examples. |

Run `dsprout context` before editing a reviewed project. It builds the local
bootstrap, reads its offline `inspect --json` response (up to 1 MiB) and
selects the account reference when the registry contains `account:setup`.
Other apps default to web. Choose the reference explicitly with
`dsprout context account`, `web`, `data` or `queue`. The installed CLI supplies
the advice, so local documentation edits do not change it. Check the current
interfaces for differences. Review authority with `dsprout capabilities --json`.

`dsprout context --json` returns schema version 1 and operation `context`.
Its data includes application name and version, routes as [method, path],
migrations as [version, name, checksum], jobs as [name], the selected topic,
reference text and a next step. These are declarations. They cannot establish
which migrations are applied or grant permission to perform an operation.

`dsprout verify` forces `@verify` first in dev, then in release. It stops on
the first failure and reports the profile with up to 8 KiB of build diagnostics
on stderr. For detailed output run `dune build --root . --profile dev --force @verify`
or substitute `release`. The default starter checks need no database.
Review any additional tests before running them.

`dsprout verify --json` runs both profiles and returns the compiled
[`verify --examples --json` result](verify-output-v1.schema.json) on success.
An explicit `--examples`, migration pin or help flag selects just the compiled
application verifier as before. For example, use
`dsprout verify --expect-migration-version VERSION --expect-checksum SHA256 --json`
for a reviewed pin. Passing the build checks does not establish this comparison.

For example, create a typed job in two steps and review the result.

```sh
dsprout make:job:preview send_receipt --job-version 1 --json
dsprout make:job send_receipt --job-version 1
```

The generator writes one source file exclusively. Follow the starter’s
registration instructions, review build changes, update the approved pins
and use `dsprout inspect --json` to confirm what the app actually linked.

On an authorized development database with the migration binding configured,
use `dsprout migrate:status --json` and `dsprout migrate --pretend --json`.
Review the plan before applying it with `dsprout migrate`. No launcher
command selects development mode, adds `--force`, grants permission or
retries an operation. With no `FRAMEWORK_ENV`, production rules apply.
Use `dsprout capabilities --json` to review the app’s gates.

### Execution and trust

Project commands compile and run local code, including `list` and
application help. Review the checkout, toolchain, PATH, source, pins and
any existing build artifacts first. The marker identifies completed
generation but cannot establish trust. Use an owner-controlled root
containing the regular empty `.framework-generated` file, the build
manifest and `bootstrap/main.ml`. Use a private working directory without
concurrent writers. Keep secrets outside build inputs.

The installed launcher runs the policy tool’s source checks before Dune.
A failed check or build stops the command. It reuses the local `_build`
for development, so still follow the separate clean-build
`framework-policy verify-inputs` procedure for deliverables. The launcher
does not repin inputs. Do not nest it in a Dune rule or set a custom Dune
workspace or build directory.

The application receives its arguments directly, with the caller’s
environment and standard input. The launcher leaves JSON, exit codes and
signals to the compiled app. Launcher refusals with `--json` use operation
`dsprout` and exit 2. Build diagnostics go to stderr. The compiled executable
remains available for running independently of a source checkout.

### Existing scripts

`framework-new NAME` keeps its generator behavior. The older
`dsprout NAME` shorthand still works outside an app for non-command
names. Prefer `dsprout new NAME` to avoid ambiguity. Existing generated
applications with current pins and the completion marker can use their
registered commands without regeneration. Older applications may display
their own name in help or lack the `@verify` target.

## Application structure

The generated source separates ordinary routes and escaped views from the
reviewed composition root, typed repository and migration declarations. Each
application link depends on the policy stamp for both ordinary libraries.
The verifier reads their compiler-generated byte and native archive membership
and compares it with the ordinary source set. It checks the corresponding
object metadata, native archive payloads, interface identities and source
digests before scanning every
Dune-declared implementation and interface annotation. It also retypes the
ordinary sources with strict alias dependencies and the reviewed visible
libraries. Adding a module to an ordinary library requires adding its source
and registering it in that library's Dune stanza. The same stamp then covers it.

The gate trusts the reviewed Dune link recipe, the compiler, the approved
dependency packages, and the separate bootstrap, configuration, repository,
job-composition and migration modules. Review changes to those inputs and
register each new ordinary library's verifier stamp in the application
link. The byte annotations are the typed input to policy, and the native
archive and objects provide native membership and compiler interface evidence.
The gate assumes a shared source recipe across byte and native compilation.
Arbitrary build rule edits, native-only source transformations, replacement
of the toolchain or its complete artifact set, and linking outside the
reviewed Dune target remain outside this verification.

The initial migration is registered in Dune and in the compiled manifest.
Keep applied sources immutable. Run `inspect --json` after edits to read the linked
route, migration and command declarations without loading credentials or starting
the server. `capabilities --json` reads, also offline, which commands need an
operator grant in production and of which class ([command capabilities](discovery.md#command-capabilities)). Installing the application places the declared stylesheet in the
package share directory. The default and preprovisioned profiles publish manifest v7 with the declared GET and HEAD stylesheet routes. Inspection requires no asset files. At startup the loader reads the stylesheet from the reviewed `public/` tree.

The project pins direct dependencies in its opam manifest and records resolved
versions for the qualified Darwin switch in its opam lock. Provision the installed
framework packages and the approved PostgreSQL binding for that switch.
Both files are pinned in `policy-inputs.b2`, but a pin binds only through
review: provision the switch that runs `framework-policy verify-inputs` and the
deliverable build only from reviewed inputs (a reviewed lock and package
repository), never from an unreviewed checkout's lock. The lock is required
in the manifest only while it exists: a reviewed repin that deletes it is not
refused, and `opam install --locked` then falls back to the unlocked `.opam`
file, so review the manifest diff for a removed lock pin. A root `opam` file
or `opam/` directory, which opam would read in place of the pinned `.opam`
files, is refused (`opam-input`).
Authenticated and online-index starters declare `base-unix` for the OCaml
`unix` library. To check the generated manifests against local framework
package metadata, use `test/application_skeleton/check_package_pins.py`
with `--generator _build/default/bin/framework_new.exe`. Add `--locked`
to check the qualified Darwin locks. Both `ocaml-system` and
`ocaml-base-compiler` are accepted at exactly 5.5.2. Older generated locks
may require the system compiler. Review a fresh lock and repin it using
the process above before switching compiler providers.
The check runs the opam solver in
dry-run mode. The
development listener is loopback-only and requires an explicit development or
test environment. Database commands use separately configured migration and
runtime roles over private Unix sockets and apply the standard production
write guard. Each command validates its typed settings before using them.
Every database read and write is an audited operator command. In
production each one needs `--grant FILE`, a verified operator grant for that
exact invocation (spec Decision 10 of agent-dev-03), consumed with its signed
audit intent once `audit:key-init` and `audit:install --force` (with a
bootstrap grant) have installed the pinned operator audit store from
`database/audit/`: reads, `--pretend` previews and `audit:verify` take a
`read` grant, notes writes a `write` grant and migration commands
(`migrate`, `migrate:rollback`, `migrate:bootstrap` and the online index
writes) a `migration` grant. Without one they are refused with
`grant_required` before any session. A `--grant` in development or test is
`grant_invalid`. `account:setup`, the `*:deliver-once` commands and `serve`
stay refused in production with or without a grant. Register a new read with
`read` and a new write with `write` and one of the registry's selectors
(`` `Forced `` for a write class, `` `Migration_previewed `` for a migration
with a `--pretend` preview, `` `Migration `` with the online index writes,
`` `Local `` in the authenticated starters, which have no `` `Forced ``). The
registry owns `--force`, `--pretend` and `--grant`, decides the audit scope
and grant class from them and passes the parsed `force` and `pretend` to the
body; `command` declares no `--pretend` variant and a listener must come from
`listener`. Its declared effect kind, the selector it uses and a body that
honours `force` and `pretend` are reviewed source. See
[the operator audit](audit.md#generated-applications-and-the-scheduler-example)
and [operator grants](grants.md).
Use `serve --http-domains N` with a count from one to four (default one).
Each worker constructs its own HTTP registry, including routes for the shared
startup asset snapshot. The authenticated owner-notes starter and its optional
frontend split the account and notes pool capacities independently. Each role
has four connections and sixteen waiting slots across the process. Compiling
registration or recovery into the listener restricts it to one serving domain.
See the generated README, [configuration guide](configuration.md),
[provider lifecycle](lifecycle.md) and [PostgreSQL guide](postgresql.md).

## Qualification

Run `dune build @test/application_skeleton/runtest` through the pinned switch
for deterministic previews, invalid paths, concurrent reservation, and
interrupted publication. Run the installed-consumer fixture to reproduce
package qualification with `PG_BINDIR` pointing at the owned test server
installation:

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/application_skeleton/test_generator.py --profile release
```

The fixture stages the packages, uses only the installed application libraries
to build in a separate directory, edits typed source and checks its recompiled
inspection and page, installs and serves the packaged asset from a separate
prefix, and exercises migrations and repository commands in an
owned PostgreSQL cluster.


The generated CLI supports `migrate:rollback --expect-version VERSION --expect-checksum SHA256 --pretend --json`. Read the target from `inspect` and review the down steps before an authorized rollback. The migrator checks live history under lock. The starter notes migration is irreversible. The installed fixture generates a second, reversible migration using the installed CLI, registers the original source, and checks that rolling it back preserves the original notes. [Migration operations](postgresql.md)

The generated notes repository supports lookup, insertion, bounded listing, keyed update and deletion. `notes:find ID --json` accepts a canonical positive decimal ID and returns a row or null. Update and delete require an exact key match, the corresponding PostgreSQL grants and the production write guard. The generated README lists the grants for each operation. These commands operate on the starter's shared notes table. The optional authenticated profile provides owner-private browser CRUD.


From the generated application root, run `make:migration:preview create_labels --migration-version 20261205000002 --json` through the application executable to inspect the exact source and destination. Use `make:migration` with the same arguments to create it exclusively. Review the table name and down action, register the module in the migrations Dune stanza and manifest, record the stanza's new digest in `policy-inputs.b2` with `framework-policy pin-inputs` (every Dune build file, `tools/` file and root `.opam` and `.opam.locked` file of a generated application is pinned), rebuild, then check `inspect --json`. The generator leaves registration and database execution to those explicit steps. If a write is interrupted, inspect the destination before retrying.

Applications generated before commit 8148eaf pinned only some `dune` files, and none generated before the `tools/` pin covered `tools/embed_docs.ml`, the source of the program `bootstrap/dune` runs during the build. The current `framework-policy` refuses their gated builds and `framework-policy verify-inputs` (`unpinned-build-file`, `unpinned-build-tool`) until the author repins. Remove any symbolic link outside `_build` and dot or underscore directories (the checks refuse them, `symlink`). Review every `dune` file, `dune-project`, the root `.opam` and `.opam.locked` files and every file under `tools/`, for example against `dsprout new APP --preview --json` with the same version and flags. Then run `framework-policy pin-inputs` and `framework-policy verify-inputs` from the application root. `pin-inputs` writes the manifest for the tree as it is: the generator's required files, every build file, every `tools/` file and every root `.opam` and `.opam.locked` file. It records digests and does not review anything. Every application generated before the commit that added `(cram disable)` to the generated `dune-project` and pinned the root `.opam.locked` file must also be repinned: add `(cram disable)` to its `dune-project` as a fresh preview shows (under `(lang dune 3.20)` Dune otherwise runs any `*.t` file, including one named `.x.t` or `_x.t`, or `*.t/run.t` as shell commands on `dune runtest`; without it the gates, `pin-inputs` and `verify-inputs` refuse the tree, `cram-enabled`; they read `dune-project` as S-expressions and require exactly one top-level `(cram disable)` form and no other top-level `cram` form, so a `(cram disable)` line inside a string does not count and a datum (`#;`) or block (`#|`) comment is refused), remove any `*.t` file or directory (`cram-test`), review the lock file, then run `pin-inputs` and `verify-inputs` as above. Rename any `bootstrap/Dune`-style spelling back to the pinned name (`build-input-pin`), and delete a leftover `.policy-inputs.b2.new` after inspecting it (`stale-manifest`).

Migration commands use the same diagnostic codes as the demo CLI. For example, `migration_drift` identifies an applied version whose compiled checksum changed, `unknown_migration` identifies an applied version absent from the executable, and `unsafe_migration_ledger` signals an ownership or privilege failure. Review the deployment and ledger using a separately authorized connection. After `commit_unknown`, reconcile before retrying.

### Compiled templates

Add `--templates` to generate an editable `resources/views/home.fwt` and its
ordinary OCaml model in `home_model.ml`. For example,
`dsprout new sample-notes --templates --preview --json` displays both files,
the Dune rule, and the compiler pin before creating the application. The normal
application build compiles the template and checks the generated views library
with `framework-policy`. The compiler is a build dependency. The installed
application serves the resulting OCaml view. The generated application's offline
`docs --topic workflow --json` command identifies the editable template and
model. From the generated project root, run
`framework-view-compile --inspect --json resources/views/home.fwt` to discover
field uses and rendering contexts. Then run `dune build resources/views/policy.checked`
to check those uses against the OCaml model. Authenticated and recovery profiles
retain their respective navigation links. [Template language](views.md)

### Opt-in concurrent indexes

Pass `--online-indexes` to `dsprout new NAME` to enable concurrent-index commands
in either starter profile. The generated `bootstrap/online_index_plans.ml`
starts empty. Register only reviewed `Migrator.Online.plan` values built from
typed `Schema.Index` descriptors, then build and inspect. The compiled command
manifest distinguishes offline plan listing, read-only status and preview, and
guarded apply and recovery. The option creates no index, grants or journal.

The generated application uses its distinct migration owner through
`FRAMEWORK_MIGRATION_DATABASE_URL`. The existing production write guard and
pinned plan and attempt checks apply. After an interruption, inspect on a fresh
connection before asking an authorized operator to reconcile or apply again.
[Concurrent index runbook](postgresql.md#concurrent-b-tree-creation)

The independent fixture builds both starter profiles with and without the
option from staged packages. It checks the compiled help, inspection and schema
contracts, verifies that the runtime credential cannot execute DDL, and
withholds the acknowledgement for an index intent on an owned PostgreSQL
cluster.

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/application_skeleton/test_online_indexes.py --profile release
```

## Optional authenticated starter

Run `dsprout new private-notes --authenticated --preview --json` to review
the full file plan. Generate with `dsprout new private-notes --authenticated`.
The profile links the normal sign-in, logout, and owner-private notes routes and
omits the shared notes CLI. Offline `inspect --json` lists protected actions,
the static GET/HEAD declarations and the local `account:setup` command.

Follow the generated README to apply the three compiled migrations, provision
accounts through private stdin, and configure distinct private-socket logins
for account sessions, note operations and setup. Start the development listener
and use the same numeric loopback origin for `/login` and `/account/notes`.
The authenticated starter uses preprovisioned accounts. Email registration and
delivery remain opt-in extension wiring. [Owner-private notes](owner-notes.md) ·
[Account provisioning](accounts.md)

The authenticated listener defaults to v1 password verification.
`serve --account-passwords=mixed` reads both reviewed profiles during a
rollout. Once every listener can read v2, a migration owner can apply the
generated `config/account-rehash-grants.sql` and an operator can configure the
separate `FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL` for
`serve --account-passwords=promote`. This option preserves the same private
notes, enrollment and recovery bindings. Ordinary migration and startup do
not apply the promotion grants. [Password rehash rollout](accounts.md#opt-in-password-rehash)

Run the independent installed and native-browser qualification with the pinned
switch, PostgreSQL binaries in `PG_BINDIR`, and an installed Chrome or Chromium:

```sh
opam exec --root .opam-root --switch . -- \
  python3 -B test/application_skeleton/test_authenticated.py --profile release --both
```

Use `--both` for the server-rendered starter and the optional JavaScript
frontend, `--frontend` for just the latter, or omit both flags for the
server-rendered starter. Repeat with `--profile dev` for development.

Every generated project includes an `AGENTS.md` with its offline discovery commands, role boundaries and migration recovery workflow. The file is included in the deterministic generator preview.

## Verify the installed migration manifest

Use the installed application's `schema --json` command to list its embedded
output contracts. `schema CONTRACT --json` returns a reviewed JSON Schema under
`data.document`. Use `inspect-output-v7` for the default and preprovisioned profiles, or
`inspect-output-v11` with registration and `inspect-output-v12` with recovery. All profiles support lookup
from an empty directory before application startup. [Offline schemas](discovery.md#offline-output-schemas)

All profiles support `verify --expect-migration-version VERSION --expect-checksum SHA256 --json`. Run the installed application binary with the version and checksum saved during source review and build. The command reads its linked manifest without loading database settings. It returns the application identity and matched migration, or a stable error for a malformed pin, an absent migration or a different checksum. Add `--examples` to check that the assembled registry exposes the named public home GET and the initial migration still matches its reviewed snapshot pin. Success reports `public_route` and `typed_migration`. A mismatch returns `example_verification_failed` with exit 2. Omitting the flag preserves ordinary pin-only verification. Live history is available separately through `migrate:status`. [Verification result schema](verify-output-v1.schema.json)

Add `--registration` to `--authenticated` for verified local self-registration.
The generated application includes a separate worker login and an explicit
one-turn local capture command. Its inspect manifest version is 11 and the
matching schema is available through `schema inspect-output-v11 --json`.
[Generated registration setup and qualification](account-registration.md#generate-the-local-profile)

## Typed job declarations

From a reviewed generated application root, run the preview first.

    dsprout make:job:preview refresh_bookmarks --job-version 3 --json
    dsprout make:job refresh_bookmarks --job-version 3 --json

The preview returns the exact source and destination without creating the job. The write exclusively creates `app/jobs/job_refresh_bookmarks_v3.ml`.
Names are lowercase ASCII identifiers that start with a letter and may contain
digits and underscores. Versions are canonical decimal integers from 1 through
65535. [Job scaffold result schema](make-job-output-v1.schema.json)

The generated module declares a bounded `Run` payload. Review the definition
before publishing a version. Add the module in `app/jobs/dune` and register its
exact declaration and reviewed handler in `App_jobs.declarations` and
`App_jobs.bindings`. Rebuild, then
use `inspect --json` to check the job identity, codec and worker profile. A
duplicate or otherwise invalid registry fails before command dispatch.

For a routed standalone job, pass `--queue NAME` and optional repeated
`--allow-queue NAME` to the preview and write commands. The linked app exposes
the default and allowlist in inspect v23 after registration.
[Named queue setup](queue-named-routing.md)

A separate reviewed composition binds the job to a producer, a worker and its
domain intent and receipt adapters. Run them only with provisioned queue
storage and separate authorized roles. Scaffolding performs only the source
operation and leaves publication and execution to that composition.

## Local account recovery

Add `--recovery` to an authenticated application. It composes with
`--registration` and `--frontend`. The generated project includes reviewed
recovery migrations, separate listener and worker grants, and its own setup
instructions. The registered forms are `/forgot-password` and `/reset-password`.
Obtain an anonymous session at `/login` first. Both submissions require the
linked account guard and CSRF token.

The listener uses the recovery producer role on the same private Unix-socket
database as the account runtime. It stages encrypted jobs and accepts reset
codes. The one-turn worker uses a separate private-socket role which can claim
mail and cannot insert reset slots or change account credentials. Only the
explicit worker command opens the configured local capture process. The recovery
key file is shared between these services and must be kept private.
`recovery:key-init` and `recovery:deliver-once` appear in inspect v12 with
`workspace_write` and `database_write_local_mail` effects respectively.

Run the combined installed native browser fixture with the pinned switch,
disposable PostgreSQL binaries and Chrome configured:

```sh
opam exec --root .opam-root --switch . -- python3 -B \
  test/application_skeleton/test_registration.py --frontend --recovery
```

## Same-origin notes frontend

Add `--frontend` to the authenticated starter to generate a browser client
with an independently editable ES module and stylesheet. It also composes
with `--registration`.

    dsprout new private-notes --authenticated --registration --frontend

Follow the generated README for private-socket PostgreSQL setup, migrations,
account provisioning or local enrollment, and the listener. Open `/notes-app`
and sign in at `/login`. The installed app ships the module and stylesheet in
its normal asset directory. The OCaml listener snapshots the exact files and
serves them on its own origin. The client builds and runs without a separate
frontend server or package manager.

The public shell contains navigation and client code. A verified account grant
protects `GET /account/notes/data`. The typed JSON:API projection returns at most
10 `owner-note` records. Each record contains a decimal string `id` and the
`body` and decimal string `revision` attributes. A note body accepts up to 160
UTF-8 bytes of printable text. Unknown query parameters are refused. The
client renders accepted values with DOM text and value properties.

Create, update and delete use the existing exact form POST routes under
`/account/notes`. The client reads the hidden CSRF field from an inert
same-origin form document. The action names remain fixed by the code, and
the session and CSRF cookies remain HttpOnly. A live grant, CSRF match and
exact Origin are checked before a write. The API and the traditional notes
page share the owner-scoped repository and its revision checks. The client pins its loaded workspace to the CSRF field it read before and
after retrieving the notes. A changed sign-in clears notes and drafts from the
old workspace. Returning to the tab rechecks that binding. A write whose
outcome cannot be confirmed hides and disables editing until an explicit
reload. The submitted draft is cleared. Unrelated drafts survive a refresh
only when the account binding, note identifier and revision match.

The reviewed shell opts into `connect-src 'self'`. Its external script and
stylesheet come from the same origin. The account pages continue to use
their protected form policies. The generated listener remains limited to
loopback development and test.

Run `test/application_skeleton/test_authenticated.py --profile release --frontend` through the pinned switch to qualify the independently installed preprovisioned frontend at three serving domains.

[Native frontend fixture](../test/application_skeleton/notes_frontend_browser.py) ·
[Installed enrollment and frontend driver](../test/application_skeleton/test_registration.py)

## Typed repositories

Use `make:repository:preview NAME --table TABLE --json` to review typed
repository source. The matching `make:repository` writes one source file
under `app/repositories`. Register only reviewed modules and supply the
separate schema and grants. [Repository generator](repository-scaffolding.md)

Use `make:package:preview NAME --json` to inspect an installable, pure view
extension. Create the package with `make:package NAME --json` and register
its reviewed dependency and compiler artifacts explicitly.
[Package scaffolding](package-scaffolding.md)

Use `make:resource:preview NAME --type TYPE --json` to review a typed
JSON:API resource and `make:resource` with the same declaration options to
create its source. Explicit `--field` arguments select text attributes.
Register the generated module, authorized projection and route in reviewed
application composition. [Resource scaffolding](resource-scaffolding.md)

Use `make:policy:preview NAME --json` to review a typed owner policy and
`make:policy NAME --json` to create its source. Register the module with
reviewed authenticated composition and a scoped repository. [Policy generator](policy-scaffolding.md)


## Inspect the runtime schema

Use `db:show --json` to list selectable public tables and `db:table TABLE --json` to inspect the columns visible to the notes runtime role. The default starter reads `FRAMEWORK_DATABASE_URL`. Authenticated starters use the dedicated `FRAMEWORK_OWNER_NOTES_DATABASE_URL` binding. Use `db:has-index TABLE INDEX --json` to check a named index through the same binding. Use `db:columns TABLE --json` and `db:indexes TABLE --json` for paginated column and index listings. These commands declare a live database read. Resolve their success and diagnostic contracts offline with `schema --operation db:show --json` or the respective catalog operation. The success-only v1 documents remain available by name. [Database inspection](postgresql.md#live-column-inspection)

## Bootstrap a fresh database

Run `migrate:snapshots --json` offline to list the compiled baselines. The default starter includes `initial_notes`. The authenticated starter and its enrollment, recovery and frontend options include `initial_accounts`. Each baseline pins the first released migration independently of the current manifest. Review its checksum, cutoff and `matches_manifest` flag. The installed-starter tests compare bootstrap with pinned migration replay on a separate copy of the empty database. They compare public table rows, catalog definitions and grants, and the ordered migration ledger. [Starter qualification](../test/application_skeleton/check_snapshot.py)

On an exclusively provisioned empty database, `migrate:bootstrap NAME --expect-checksum SHA256 --pretend --json` checks the target and lists the SQL actions. After authorization, remove `--pretend` to apply the reviewed prefix. The migrator records that prefix in batch one. Use `migrate:status --json` to see which migrations still need to run before configuring application grants. The production write guard also requires `--force`. [Snapshot checks and recovery](postgresql.md#reviewed-schema-bootstrap-for-a-fresh-database)

## Check recipient forms before compiling an application

Use the installed generator without an application name. These commands run
offline and never create a project or contact a database. Supply field names
and declared byte limits only. Never supply submitted values or tokens.

```sh
dsprout --check-recipient-form --json
dsprout --check-recipient-form --field key:41 --field title:64 --field stage:5 --json
```

A protected action page can render up to **64 actions** and 16 paragraphs
of 160 bytes each. The complete response still has a 256 KiB cap. Budget
for the rendered HTML, including escaping and tokens. Paginate before
exceeding either bound. Keep each target prefilled. For state-dependent
controls see [typed workflows](typed-workflows.md#the-shared-rule).

The first call reports limits. The second checks a proposed edit form.
A single key may encode an ID and revision. Decode and validate both, derive
ownership from the authenticated grant, and keep revision checks in the
repository. The key alone grants no access.

| URL-encoded recipient form constraint | Limit |
| --- | --- |
| Application fields | Up to 3 distinct names, plus the framework-provided `_token` |
| Application field name | 1–32 lowercase ASCII letters or underscores, excluding `_token` |
| Decoded application value | 64 bytes before trimming |
| Entire encoded body | 4096 bytes including CSRF and percent encoding |

These bounds govern `Account_service.Input.recipient_change` and
`protected_form`. JSON, multipart and account login have separate rules.
The checker validates the proposed field list, without inspecting application
code. Server-side enforcement still applies on every request.

For larger forms, use [an explicit typed declaration](validation.md#larger-protected-forms)
and pass `~forms:[Account_page.form_post "save" form save]` to
`Account_page.routes`. Compact `~posts` and typed `~forms` may coexist on
one page. They share session, CSRF, origin and clean redirect handling.
Check the larger declaration offline with
`dsprout --check-recipient-form --extended --field subject:80 --field detail:256 --json`.
The extended limits include `max_total_value_bytes` for decoded application
values. Existing forms retain their original limits.

The schema-version 1 JSON operation is `check:recipient-form`. Exit 0 returns
`data.field_count` and `data.limits`. Exit 2 reports `error.code` and
`error.message` for invalid declarations. Codes are `too_many_fields`,
`value_too_large`, `duplicate_field`, `invalid_field_name`, `reserved_field`,
`invalid_field_spec` and `invalid_profile`. The last code covers incompatible
generator options. Specify each byte limit as an unsigned decimal integer.
