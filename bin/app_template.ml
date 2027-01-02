let version = "0.1.0"

let dependencies = [
  "ocaml","5.5.2"; "dune","3.25.0"; "framework-core","0.1.0~dev";
  "framework-view","0.1.0~dev"; "framework-http","0.1.0~dev";
  "framework-policy","0.1.0~dev"; "framework-db","0.1.0~dev";
  "framework-migrate","0.1.0~dev"; "framework-queue","0.1.0~dev"; "framework-audit","0.1.0~dev";
  "cmdliner","2.1.2"; "yojson","3.0.0";
  "eio","1.6"; "eio_main","1.6"; "caqti-eio","3.1.0"
]

(* The operator audit store: its own pinned manifest and ledger, separate
   from App_migrations, installed by audit:install --force. *)
let audit_store_dune = {|(library
 (name app_audit_store)
 (wrapped false)
 (modules app_audit_store m20261207010000_create_operator_audit m20261207020001_provision_operator_audit
  m20261207111020_add_audit_key_pin m20261208120000_add_operator_grants)
 (libraries framework-db framework-migrate framework-audit.postgres))
|}

let audit_store = {|(* The reviewed operator audit store, separate from App_migrations and
   installed only by audit:install --force under its own ledger. audit:install
   refuses a compiled manifest that differs from these pins. Never edit these
   migrations or pins; a capacity change is a new reviewed migration. *)
let manifest = Framework_migrate.Migration.manifest [
  M20261207010000_create_operator_audit.migration;
  M20261207020001_provision_operator_audit.migration;
  M20261207111020_add_audit_key_pin.migration;
  M20261208120000_add_operator_grants.migration;
]

let pins = [
  "20261207010000", "658b8bd65881a2066c634c074d1e318ec9a828f905a1f66a3bff51e0314dea87";
  "20261207020001", "21dfc90463741d905b6ccc1b6974002ccdc44d585e63cfb257898cc127ed7e37";
  "20261207111020", "4a1445a1f4eafd3915463208092714556ff989e1c673848f4a6a829e3791e9de";
  "20261208120000", "f6013962627f8830093999f6ec7281aefbfdd18537444c6bc647c9b2d3c7a8a1";
]
|}

let opam ?(build_tools = []) deps =
  let dependencies = List.map (fun (name, version) ->
    match name with
    | "ocaml-system" ->
        (* The Darwin snapshot records the system compiler. Hosted switches
           build the same pinned version from source. Keep both exact. *)
        Printf.sprintf "  (%S {= %S} | %S {= %S})"
          name version "ocaml-base-compiler" version
    | _ ->
        let condition = if List.mem name build_tools then "build & " else "" in
        Printf.sprintf "  %S {%s= %S}" name condition version) deps in
  "opam-version: \"2.0\"\nversion: \"" ^ version ^ "\"\n" ^
  "synopsis: \"Typed OCaml development application\"\n" ^
  "build: [[\"dune\" \"build\" \"-p\" name \"-j\" jobs]]\n" ^
  "depends: [\n" ^ String.concat "\n" dependencies ^ "\n]\n"

let readme = {app|# Generated OCaml application

The editable project uses installed framework packages. Its initial migration is
registered explicitly in `database/migrations/app_migrations.ml` and the local
Dune stanza. Preserve applied migration definitions and checksums. Add new versions
to the registry after reviewing their actions and database scope.

- `routes/` declares the public route and its reason.
- `resources/views/` builds escaped HTML through the typed view library.
- `public/static/` contains the deployable static assets explicitly listed at startup.
- `app/repositories/` validates and binds notes inputs and bounds returned rows.
- `database/migrations/` owns typed DDL and the immutable migration registry.
- `bootstrap/` owns the CLI, listener, static asset loading and operation-specific credentials.

Use the pinned opam environment in which the framework packages and the reviewed
PostgreSQL binding were installed. The .opam file pins direct dependencies. The
.locked file also records the transitive versions of the qualified Darwin switch.
The lock accepts either the system or opam-built OCaml 5.5.2 compiler.
Use `opam install . --deps-only --locked` with the matching package repository and
approved native binding provisioned. Both files are pinned in policy-inputs.b2,
which binds only through review: provision the toolchain that verifies and builds
deliverables only from reviewed inputs. The default application does not activate
optional database extensions.

The build checks the compiler artifacts for the ordinary route and view
modules. Keep database and filesystem authority inside the reviewed repository,
migration, and bootstrap modules. Startup owns the asset provider, and each
prepared page request owns a fresh typed page service. Inspection constructs
the route declarations without booting either provider. The schema command serves
the compiled contracts from `bootstrap/cli_schemas.ml`.

    dsprout context
    dsprout verify
    dsprout inspect --json
    dsprout schema --json
    dsprout schema inspect-output-v7 --json
    FRAMEWORK_ENV=development dsprout serve --port 8080

The listener accepts development and test on 127.0.0.1. The process chooses
development, test or production through `FRAMEWORK_ENV`; absence selects
production. `--port` and `--assets` override `FRAMEWORK_PORT` and
`FRAMEWORK_ASSET_ROOT` respectively. The defaults are 8080 and `public`.
Use `serve --http-domains N` to select one to four serving domains. The default
is one. Each domain builds its own routes from the same startup asset snapshot.
A supplied invalid setting fails startup, with only the setting name in the
diagnostic. Pass a reviewed asset root if it is outside the working directory. Installing the
application packages its stylesheet under `share/APP_PACKAGE/public/`; use that
directory as the asset root for the installed executable. Application routes appear in offline inspection. The loader also registers exact GET and
HEAD routes for each declared static asset after reading its startup snapshot.
Production ingress and a qualified PQ transport are separate operator work.

Provision a database dedicated to this application before running its migrations.
For authorized database commands configure `FRAMEWORK_DATABASE_URL` for a
restricted runtime login and `FRAMEWORK_MIGRATION_DATABASE_URL` for a distinct
migration owner. Both use operator-provisioned private Unix sockets. For listing,
lookup and creation, grant SELECT on id and body, INSERT on body, and USAGE on
the identity sequence. To enable edits also grant UPDATE(body). To enable
deletion grant DELETE on notes. The migration grants no runtime privileges.
Use test-only roles and an owned cluster for verification.

    FRAMEWORK_ENV=development dsprout migrate --pretend --json
    FRAMEWORK_ENV=development dsprout migrate --json
    dsprout migrate:status --json
    FRAMEWORK_ENV=development dsprout notes:add 'First note' --json
    dsprout notes:list --json
    dsprout notes:find ID --json
    FRAMEWORK_ENV=development dsprout notes:update ID 'Edited note' --json
    FRAMEWORK_ENV=development dsprout notes:delete ID --json

Replace ID with the decimal ID returned by notes:add. A missing row produces
null for lookup and a write_conflict for a keyed update or deletion.

Use make:package:preview NAME --json to inspect a standalone pure view
extension before creating it with make:package. Review and register the
installed package explicitly with the view library and policy inventory.

Use make:resource:preview NAME --type TYPE --json to review typed JSON:API
projection source before creation with make:resource. Add one --field FIELD
for each authorized text attribute. Register the source and route explicitly.

Use make:policy:preview NAME --json to inspect an owner policy and
make:policy NAME --json to create it under app/policies. The generated
module uses reviewed authenticated recipient grants. To use it, register
it in a reviewed authenticated application and bind a protected route and
its scoped repository lookup. The default listener does not activate accounts.

Use dsprout make:job:preview NAME --job-version VERSION --json to inspect a typed job
declaration. Use --chain-step for an ordered chain step or callback, or
--batch-job for a batch member or callback. Use --queue NAME for a named
standalone job, --routed-chain-step with --queue NAME for a named chain
member or callback, or --routed-batch-job with --queue NAME for a named batch
member or callback. Choose one mode per declaration. Create it with dsprout make:job
using the same name, version and options.
Review the payload, register the module in app/jobs/dune, record that file's
new digest in policy-inputs.b2 and bind a reviewed handler in App_jobs.registry. To publish a named chain plan, edit
bootstrap/chain_catalog.ml with the reviewed ordered steps and callback
bindings. Build and check inspect --json. Queue submission and execution
require their own reviewed composition.

To add a migration, run make:migration:preview NAME --migration-version VERSION
--json, then make:migration with the same arguments in the application root.
Review the new source, register its module in the migrations Dune stanza and
App_migrations.manifest, record the stanza's new digest in policy-inputs.b2,
rebuild, and check inspect --json before any live
migration preview or write. VERSION is 14 decimal digits. To check the reviewed
pin offline, run verify --expect-migration-version VERSION --expect-checksum
SHA256 --json against the binary you intend to use.

Use migrate --expect-version VERSION --expect-checksum SHA256 --pretend --json
to preview exactly the next migration. After separate authorization, pass the
same pin without --pretend to apply just that migration. Use migrate --step
to give each pending migration its own rollback batch.
Preview a reviewed rollback using migrate:rollback --expect-version VERSION
--expect-checksum SHA256 --pretend --json. Copy the version and checksum from
inspect. The starter notes migration is irreversible. Register an explicit down
definition when authoring a new reversible migration.

An unset environment is production for database commands. In production every
database read and write needs --grant FILE, an operator grant issued for that
exact invocation, and a write also needs --force; neither replaces separate
operator authorization. Inspect live state after an unknown commit before
issuing another write.

Register a new database read in bootstrap/main.ml with read, and a new write
with write and the registry's forced or migration_previewed selector; the
registry decides the audit scope and grant class from it. The declared effect
kind, the selector chosen and a body that honours --force and --pretend are
reviewed source.

Generation is complete when `.framework-generated` exists. If a run is
interrupted before publication, inspect the retained files and move the
incomplete directory aside before generating again. The generator refuses
existing destinations. Its offline preview is deterministic and does not
inspect or change the destination.
|app}

(* The pinned build inputs (policy-02 Amendment 8): every Dune build file
   the generator writes and every file under tools/, the sources of the
   build-time program bootstrap/dune runs (any of them can run code during
   the build), with the root package file added by the generator. Every
   gate rule depends on every dune, dune-file and dune-project file of the
   tree, every tools/ file, the root opam files, the manifest, a root dune-workspace and the refused variables, so
   each gate reruns (and its cache key changes) when any pinned or refused
   input changes; the gate itself verifies them, requires the fixed set
   below to be listed and refuses any unpinned build file. The root dune
   file binds the package install to both gates (install_gates), so the
   .install target, @install and dune build -p request them whatever
   bootstrap/dune says. The bare executable target is bound only through
   bootstrap/dune (link_deps, and the app_config library whose generated
   module depends on the gates): one unreviewed edit of that file unbinds
   it, which only review of the pins catches. *)
let build_file path = List.mem (Filename.basename path) ["dune"; "dune-file"; "dune-project"]
let build_tool path = String.starts_with ~prefix:"tools/" path
let pin_manifest = "policy-inputs.b2"

(* The value the root dune file fixes for every action in the tree, so an
   external OCAMLPARAM has no effect on a fresh build. "_" alone adds no
   parameter, and the gate requires exactly this value. Dune does not
   include env-vars values (or the external environment) in compile rule
   keys: objects compiled earlier under another value, by a transient
   unreviewed edit of the root dune file or another environment, are
   reused from _build or the Dune cache. Deliverable builds therefore start
   from a fresh checkout with an empty _build and the cache disabled (or a
   cache written only by builds of reviewed trees). *)
let ocamlparam = "_"

(* Appended to the generated root dune file: the package's install needs a
   stamp that depends on both ordinary-library gates. *)
let install_gates package = Printf.sprintf {|
; Installing the package (.install, @install, dune build -p) requires both
; ordinary-library policy gates.
(rule
 (target policy-gates.stamp)
 (action
  (with-stdout-to %%{target}
   (progn
    (cat %%{dep:resources/views/policy.checked})
    (cat %%{dep:routes/policy.checked})))))
(install
 (package %s)
 (section share)
 (files policy-gates.stamp
   (LICENSES/DuneSprout-Apache-2.0.txt as LICENSES/DuneSprout-Apache-2.0.txt)
   (LICENSES/DuneSprout.md as LICENSES/DuneSprout.md)))
(rule
 (alias verify)
 (deps (alias_rec all) (alias_rec runtest) policy-gates.stamp (universe))
 (action
  (progn
   (run %%{exe:bootstrap/main.exe} verify --examples --json)
   (pipe-stdout
    (run %%{exe:bootstrap/main.exe} inspect --json)
    (run %%{exe:tools/verify_summary.exe})))))
|} package

let verify_summary = {app|(* Render only the linked application's offline declarations. *)
open Yojson.Safe.Util

let field key entry = member key entry |> to_string
let () =
  let response = Yojson.Safe.from_channel stdin in
  if field "operation" response <> "inspect" || not (to_bool (member "ok" response))
  then failwith "expected a successful offline inspection";
  let data = member "data" response in
  let rows key columns =
    let row entry = `List (List.map (fun key -> `String (field key entry)) columns) in
    key, `List (List.map row (to_list (member key data))) in
  let summary = `Assoc [
    rows "routes" ["method"; "path"];
    rows "migrations" ["version"; "name"; "checksum"];
    rows "jobs" ["name"]
  ] in
  print_endline (Yojson.Safe.to_string summary)
|app}

let pins_readme = {app|
## Offline verification

For fresh dev and release checks run `dsprout verify` after reviewing source
and build inputs. For one profile run `dune build @verify` from the
project root. It builds all targets, runs tests and both policy gates, checks
compiled examples and prints the linked routes, migration versions, names,
checksums and job names. Dune may reuse successful build and test actions.
Use `--force` for a fresh test run. Use `--profile release` for release.
The summary reads the compiled manifest. It does not compare against a
previously approved migration pin or authorize a database change.
Use `verify --expect-migration-version VERSION --expect-checksum SHA256 --json`
for that independent comparison. Review command effects in `inspect --json`.

## Reviewed build inputs

`policy-inputs.b2` pins the BLAKE2b-512 digests (b2sum format) of every Dune
build file in the tree, of every file under `tools/` and of the root
`.opam` and `.opam.locked` files: the root `dune` and `dune-project`, the `dune` file of every
directory (`app/jobs`, `app/repositories`, `bootstrap`, `config`,
`database/migrations`, `resources/views`, `routes` and `tools` as
generated), `tools/embed_docs.ml` and `tools/verify_summary.ml`. Any build file can run code during
the build, and `bootstrap/dune` runs the program built from `tools/`
during the build, so a `dune` file or `tools/` file that is not pinned is
refused (`unpinned-build-file`, `unpinned-build-tool`); keep any other
program a build rule runs in `tools/`. Nested `dune-project` and
`dune-file` files are refused everywhere. `dune-project` is read as
S-expressions and must contain exactly one top-level `(cram disable)` form
and no other top-level `cram` form; a `(cram disable)` line inside a
string does not count, and a datum (`#;`) or block (`#|`) comment is
refused (`cram-enabled`): under
`(lang dune 3.20)` Dune otherwise runs every `*.t` file (including one
whose name starts with `.` or `_`) and `*.t/run.t` as shell commands on
`dune runtest`, and the checks refuse such entries anyway (`cram-test`).
A root `opam` file or `opam/` directory, which opam reads instead of the
pinned `.opam` files, is refused (`opam-input`). Pinned paths must appear with
exactly their pinned spelling in their directory listings, so a
`bootstrap/Dune` that a case-insensitive file system opens for
`bootstrap/dune` is refused (`build-input-pin`). Dune skips `_build` and
directories whose names start with `.` or `_` unless a `dune` file names
them, so build files there are not checked. Dune follows symbolic links,
and resolves them only after it has created `_build`, so a link through
`_build` reaches an ignored directory during the build; the application
needs none, and the checks refuse every symbolic link outside those
ignored directories (`symlink`), including a dangling one. Every policy
gate depends on every build file and `tools/` file of the tree and the
root `.opam` files, so an incremental or cached build reruns all gates
after any such edit. The gates refuse the build when a pinned file
differs, when a build file, `tools/` file or root `.opam` file is not
pinned, when the tree holds a symbolic link, when another `dune` file sits between
the root and a pinned directory, when a `dune-workspace` file exists in
the root (in any letter case) or an ancestor directory, and when
`DUNE_WORKSPACE` is set. The root `dune` file fixes `OCAMLPARAM` to `_` for
every compiler and gate action, so an external value has no effect on a
fresh build; the gates refuse any other value. They also require the exact
native object directory contents and matching native and bytecode imports,
and refuse an allowed interface from inside the tree unless it belongs to a
library whose `dune` file is pinned. The root `dune` file installs a
`policy-gates.stamp` that depends on both gates, so the `.install` target,
`@install` and `dune build -p` run them whatever `bootstrap/dune` says. The
bare `./bootstrap/main.exe` target requests them only through
`bootstrap/dune` (`link_deps` and the `app_config` library, whose
generated `policy_gates` module depends on both gates). After reviewing a
change to any `dune` file or `tools/` file, for example registering a
migration or job module, record its new digest with
`framework-policy pin-inputs`, which writes `policy-inputs.b2` for every
build file, `tools/` file and root `.opam` and `.opam.locked` file of the
tree as it is (it refuses a symbolic link, a cram test, a `dune-project`
without `(cram disable)`, a root `opam` file or directory, a nested
`dune-project` or `dune-file`, and a leftover `.policy-inputs.b2.new`,
`stale-manifest`), then review the manifest change with the files.

### Upgrading an application generated before every build input was pinned

Applications generated before framework commit 8148eaf pinned only some
`dune` files, and older generators did not pin `tools/embed_docs.ml`, the
source of the program `bootstrap/dune` runs during the build. With the current
`framework-policy`, their gated builds and `framework-policy verify-inputs`
refuse them (`unpinned-build-file`, `unpinned-build-tool`) until the author
repins. Applications generated before `dune-project` gained
`(cram disable)` and the root `.opam.locked` file was pinned must repin
too: add `(cram disable)` to `dune-project` and remove any `*.t` file or
directory (`cram-test`). Remove any symbolic link outside `_build` and dot or underscore
directories, review every `dune` file, `dune-project`, the root `.opam`
and `.opam.locked` files and every file under `tools/` (compare them with a fresh
`dsprout new APP --preview --json` of the same version and flags), then
run from the application root:

    framework-policy pin-inputs
    framework-policy verify-inputs

## Deliverable builds

The gates run whatever program Dune resolves for `framework-policy`, and
any Dune build file can run code during the build. A root `dune-workspace`
file (Dune also honours other letter cases of that name on a
case-insensitive file system), a `dune` file with a local public
executable of the package named `framework-policy`, or a rule action can
substitute the checker or rewrite the sources and artifacts it reads;
checks inside the gates, or after the build, cannot defend against that.
The control is the out-of-band `framework-policy verify-inputs` command,
run outside Dune from the reviewed installed toolchain before the build.
Build deliverables only this way, in a fresh checkout that nobody else
writes:

    framework-policy verify-inputs
    dune build -p APP_PACKAGE --cache=disabled
    framework-policy verify-inputs --after-build

Before the build it refuses any symbolic link outside `_build` and dot or
underscore directories (`symlink`), any `*.t` cram test (`cram-test`), a
`dune-project` without `(cram disable)` (`cram-enabled`), a root `opam`
file or directory (`opam-input`), verifies every pin, requires the
generator's pinned set, refuses every Dune build file and `tools/` file
that is not pinned (`unpinned-build-file`, `unpinned-build-tool`), any `dune-workspace*` file in the root or an
ancestor (any letter case), a `dune.lock` or dev-tool lock directory, a
root `dune-file`, a `dune`, `dune-file` or `dune-project` between the root
and a pinned library, an existing `_build`, a set `OCAMLPARAM` (any
value), `DUNE_WORKSPACE`, `INSIDE_DUNE` and every other `DUNE_` variable
except `DUNE_CACHE`, `DUNE_CACHE_ROOT` and `DUNE_JOBS`, and a
`framework-policy` on `PATH` that is not the running command; it prints
the build command. With every build file and build-time program source
pinned and no symbolic link, a substitute checker or build-time action
needs a pinned, reviewed edit. After the build,
`--after-build` repeats those input checks, requires both gate stamps and
`policy-gates.stamp`, asks the reviewed `dune` (`dune rules`) for each
gate's expanded action, reruns every gate's artifact verification itself,
outside Dune, against the fresh `_build`, and refuses a gate program that
is not the running command. That rerun is a secondary signal: it reads
state the build could have changed, so it is not the control. Install or
ship only after it prints `ok`, and only from that build: `dune install`
neither builds nor runs the gates, so never install from an older or
incrementally reused `_build`. The command has no JSON output.

The pins live in this tree: they make build-input changes explicit and fail
closed, but they bind only through review of `policy-inputs.b2` and the
pinned files, for example by branch protection or a CI comparison against a
known digest. A reviewed change that also updates its pin is not caught by
the gate. Pinned `dune` files can themselves contain build-time actions
(rules, `(include)`d files, `(dirs)` that bring in ignored directories) and
public executables that `dune install` installs into `bin/` or that shadow
`framework-policy`; review of the pinned files is the control for those,
and a reviewed rule must run only installed framework tools or programs
built from `tools/`, whose files are all pinned. Root `.opam.locked`
files are pinned only when present: a reviewed repin that deletes the lock
file (and its pin line) is not refused, and `opam install --locked` then
falls back to the unlocked `.opam` file, so review of the manifest diff is
the control for the lock file. In
particular a reviewed native-only `-pp` or `-ppx` that adds no import, for
example one that declares an `external` primitive, gives the native program
arbitrary runtime capabilities and is caught only by that review. The gates
run only when a build requests them: an unreviewed edit of `bootstrap/dune`
that drops its requests unbinds the bare executable target, and is caught
only by review of the pins; build deliverables through the package install.
Dune does not include the `OCAMLPARAM` value fixed by the root `dune` file,
or the outside environment, in its compile rule keys, so objects compiled
under another value (for example by a transient, unreviewed edit of the
root `dune` file) are reused from `_build` or the Dune cache and pass every
gate; the fresh-checkout procedure above, with an empty `_build` and
`--cache=disabled`, avoids that. Neither the gates nor `verify-inputs` can
see Dune command-line options other than the printed ones, the compiler and
findlib environment (`OCAMLLIB`, `OCAMLPATH`, `OCAMLFIND_CONF`,
`OCAMLFIND_TOOLCHAIN`, the compiler and `dune` on `PATH`) or the Dune user
configuration; use a reviewed environment.
|app}

let ordinary_policy ~library ~root ~extra_deps ~allowed =
  Printf.sprintf {|(rule
 (target policy.checked)
 (deps
  %s.cma %s.cmxa %s.a
  (glob_files *.ml) (glob_files *.mli)
  (glob_files .%s.objs/byte/*.cmi)
  (glob_files .%s.objs/byte/*.cmo)
  (glob_files .%s.objs/byte/*.cmt)
  (glob_files .%s.objs/byte/*.cmti)
  (glob_files .%s.objs/native/*.cmx)
  (glob_files .%s.objs/native/*.o)
  (:inputs %s/%s) %s/dune %s/dune-project dune
  (glob_files_rec %s/dune) (glob_files_rec %s/dune-file) (glob_files_rec %s/dune-project)
  (glob_files_rec %s/tools/*)
  (glob_files %s/*.opam) (glob_files %s/*.opam.locked)
  (glob_files %s/[Dd][Uu][Nn][Ee]-[Ww][Oo][Rr][Kk][Ss][Pp][Aa][Cc][Ee])
  (env_var OCAMLPARAM) (env_var DUNE_WORKSPACE)%s)
 (action
  (with-stdout-to %%{target}
   (run framework-policy --library %s --build-root %s --inputs %%{inputs} --compiler %%{ocamlc}%s))))
(alias (name runtest) (deps policy.checked))
|} library library library library library library library library library root pin_manifest root root
    root root root root root root root extra_deps library root allowed

let views_dune ?(templates = false) dependencies =
  let allowed = " %{lib:framework-view:framework_view.cmi}" ^
    if dependencies = "" then "" else " %{lib:framework-core:framework_core.cmi}" in
  Printf.sprintf {|(library
 (name app_views)
 (wrapped false)
 (modules home_page%s)
 (libraries framework-view%s))
|} (if templates then " home_model home_body" else "") dependencies ^
  ordinary_policy ~library:"app_views" ~root:"../.." ~extra_deps:"" ~allowed

let compiled_views ~authenticated ~recovery files =
  let links =
    (if authenticated then ["login", "/login", "Sign in"; "notes", "/account/notes", "Private notes"] else []) @
    (if recovery then ["forgot", "/forgot-password", "Forgot password"; "reset", "/reset-password", "Enter reset code"] else []) in
  let fields = List.map (fun (field, _, _) -> "; " ^ field ^ " : Framework_core.Safe_url.t") links in
  let destinations = List.map (fun (field, path, _) ->
    Printf.sprintf "let %s = Result.get_ok (Framework_core.Safe_url.of_string %S)\n" field path) links in
  let values = List.map (fun (field, _, _) -> "; " ^ field) links in
  let anchors = List.map (fun (field, _, label) ->
    Printf.sprintf "<a href=\"{{model.%s}}\">%s</a>" field label) links in
  let model = "type t = { title : string" ^ String.concat "" fields ^ " }\n" in
  let home = String.concat "" destinations ^ "let render assets title =\n  let model = { Home_model.title = title" ^
    String.concat "" values ^ " } in\n  Framework_view.View.page ~title ?assets (Home_body.render ~model)\n" in
  let contents = "{% model Home_model.t %}\n<h1>{{model.title}}</h1>\n<p>" ^
    (if authenticated then String.concat " · " anchors else "A typed OCaml application") ^ "</p>\n" in
  let dune = views_dune ~templates:true (if authenticated then " framework-core" else "") ^ {|
(rule
 (target home_body.ml)
 (action
  (with-stdout-to %{target}
   (run %{bin:framework-view-compile} %{dep:home.fwt}))))
|} in
  ("resources/views/home.fwt", contents) :: ("resources/views/home_model.ml", model) ::
  List.map (function
    | "resources/views/home_page.ml", _ -> "resources/views/home_page.ml", home
    | "resources/views/dune", _ -> "resources/views/dune", dune
    | "README.md", text -> "README.md", text ^
        "\nRun `framework-view-compile --inspect --json resources/views/home.fwt` to list the model fields, rendering contexts and source locations. Edit the template and `resources/views/home_model.ml` together. Run `dune build resources/views/policy.checked` to check the field types and the views policy.\n"
    | file -> file) files

let routes_dune = {|(library
 (name app_routes)
 (wrapped false)
 (modules web_routes)
 (libraries app_views framework-core framework-view framework-http))
|} ^
  ordinary_policy ~library:"app_routes" ~root:".."
    ~extra_deps:{|
  ../resources/views/policy.checked
  (:view-cmis (glob_files ../resources/views/.app_views.objs/byte/*.cmi))
  (:view-cmxs (glob_files ../resources/views/.app_views.objs/native/*.cmx))|}
    ~allowed:{| %{lib:framework-core:framework_core.cmi} %{lib:framework-view:framework_view.cmi}
     %{lib:framework-http:framework_http.cmi} %{view-cmis} %{view-cmxs}|}

let stable = [
  "app/jobs/dune", {|(library
 (name app_jobs)
 (wrapped false)
 (modules app_jobs)
 (libraries framework-queue.bootstrap framework-queue.declaration))
|};
  "app/jobs/app_jobs.ml", {|(* Add reviewed declarations and their exact handler bindings here. *)
let declarations : Queue_bootstrap.declaration list = []
let bindings : Queue_bootstrap.binding list = []
let registry = Queue_bootstrap.registry declarations bindings
|};
  ".gitignore", "_build/\n.env\n.env.*\n";
  "dune", Printf.sprintf {|(env
 (_
  (flags (:standard -bin-annot -w +8+74 -warn-error +8+74))
  (env-vars (OCAMLPARAM %s))))
|} ocamlparam;
  "README.md", readme;
  "config/dune", {|(library (name app_config) (wrapped false) (modules project_identity policy_gates))
; Building this library, and so the executable, runs the policy gates.
(rule
 (target policy_gates.ml)
 (deps ../resources/views/policy.checked ../routes/policy.checked)
 (action (with-stdout-to %{target} (echo "(* The ordinary-library policy gates passed. *)\n"))))
|};
  "resources/views/dune", views_dune "";
  "resources/views/home_page.ml", {|let render assets title =
  let open Framework_view.View in
  page ~title ?assets [
    h1 [text title];
    p [text "A typed OCaml application"];
  ]
|};
  "routes/dune", routes_dune;
  "routes/web_routes.ml", {|module H = Framework_http.Http

let make ?assets ~bind extra =
  match Framework_core.Safe_url.of_string "/" with
  | Error _ -> Error ()
  | Ok path ->
      match H.public_get ~name:"home.index" ~path ~reason:"Public application home" with
      | Error _ -> Error ()
      | Ok home ->
          let page = bind home (fun request () () ->
            match H.call_request request () with
            | Ok title -> H.html (Home_page.render assets title)
            | Error H.Closed -> H.text ~status:503 "Service unavailable") in
          Result.map_error (fun _ -> ()) (H.create (page :: extra))
|};
  "public/static/app.css", {|body { max-width: 44rem; margin: 3rem auto; padding: 1rem; font: 1rem system-ui, sans-serif; }
|};
  "database/migrations/dune", {|(library
 (name app_migrations)
 (wrapped false)
 (modules app_migrations m20261205000001_create_notes)
 (libraries framework-db framework-migrate))
|};
  "database/migrations/m20261205000001_create_notes.ml", {|open Framework_db

let notes = Query.table "notes"

let migration =
  Framework_migrate.Migration.create ~version:"20261205000001" ~name:"create_notes"
    ~up:[Schema.create_table notes [
      Schema.key_column (Query.Key.identity (Query.column notes "id" Sql_type.int64));
      Schema.column "body" (Sql_type.text ~max_bytes:256 ());
    ]]
    ~down:None
|};
  "database/migrations/app_migrations.ml", {|let manifest = Framework_migrate.Migration.manifest [
  M20261205000001_create_notes.migration;
]

(* Keep the released prefix checksum independent of the compiled manifest. *)
let initial_snapshot =
  Framework_migrate.Snapshot.create ~name:"initial_notes"
    ~prefix:["20261205000001", "7818c4615ca0d24a023b9d0ee014cdae7241a6f6acdf6e420d7688d0ad281192"]
    ~actions:(Framework_migrate.Migration.up M20261205000001_create_notes.migration)

let snapshots = Framework_migrate.Snapshot.catalog [initial_snapshot]
|};
  "app/repositories/dune", {|(library
 (name app_repository)
 (wrapped false)
 (modules notes_repository)
 (libraries framework-db))
|};
  "app/repositories/notes_repository.mli", {|type input
type id
type note = { id : int64; body : string }
val parse_id : string -> (id, Framework_db.Error.t) result
val find : Framework_db.Postgres.pool -> id -> (note option, Framework_db.Error.t) result
val update : Framework_db.Postgres.pool -> id -> input -> (unit, Framework_db.Error.t) result
val delete : Framework_db.Postgres.pool -> id -> (unit, Framework_db.Error.t) result
val input : string -> (input, Framework_db.Error.t) result
val add : Framework_db.Postgres.pool -> input -> (note, Framework_db.Error.t) result
val list : Framework_db.Postgres.pool -> (note list, Framework_db.Error.t) result
|};
  "app/repositories/notes_repository.ml", {|open Framework_db
module Q = Query
module P = Postgres

type input = Body of string
type id = int64
let parse_id value =
  if String.length value <= 19 then
    match Int64.of_string_opt value with
    | Some id when id > 0L && Int64.to_string id = value -> Ok id
    | _ -> Error Error.Invalid_data
  else Error Error.Invalid_data

type note = { id : int64; body : string }

let input text =
  if String.length text > 0 && String.length text <= 256 && String.is_valid_utf_8 text
     && not (String.contains text '\000')
  then Ok (Body text) else Error Error.Invalid_data

let table = Q.table "notes"
let id = Q.column table "id" Sql_type.int64
let body_type = Sql_type.text ~max_bytes:256 ()
let body = Q.column table "body" body_type
let row = Q.pair (Q.field id) (Q.field body)

let add_note = Q.insert table ~params:(Sql_type.scalar body_type)
  [Q.set body (Q.param body_type)] ~returning:row

let identity = Q.Key.identity id
let lookup = Q.find table ~params:(Sql_type.scalar Sql_type.int64) row
  ~where:(Q.equal id (Q.param Sql_type.int64))
let change = Q.update_batch identity ~params:(Sql_type.scalar body_type) [Q.set body (Q.param body_type)]
let remove = Q.delete_batch identity
let notes = Q.select table ~params:Sql_type.unit row ~where:Q.all ~order_by:[Q.asc id] ~limit:50

let note (id, body) = {id; body}
let add pool (Body text) =
  P.Unit_of_work.run (P.unit_of_work pool) (fun work ->
    P.Work.with_access ~pool work (fun access ->
      Result.map note (P.Work.find access add_note text)))

let find pool key =
  P.use pool (fun session -> Result.map (Option.map note) (P.find_opt session lookup key))

let update pool key (Body text) =
  P.use pool (fun session -> Result.map ignore (P.update_batch session change [key] text))

let delete pool key =
  P.use pool (fun session -> Result.map ignore (P.delete_batch session remove [key]))

let list pool =
  P.use pool (fun session -> Result.map (List.map note) (P.collect session notes ()))
|};
]
