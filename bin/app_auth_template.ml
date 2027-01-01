let dependencies = [
  "framework-auth","0.1.0~dev"; "framework-crypto","0.1.0~dev"
]

let bindings = {app|let account_binding =
  binding (Db.Connection_binding.local_runtime ~user:"framework_account")
    ~name:"accounts" "FRAMEWORK_ACCOUNTS_DATABASE_URL"

let notes_binding =
  binding (Db.Connection_binding.local_runtime ~user:"framework_owner_notes")
    ~name:"owner_notes" "FRAMEWORK_OWNER_NOTES_DATABASE_URL"

|app}

let account_routes = {app|let private_routes ?live ?pool () =
  let select () response = response in
  Account_browser.routes_with ~live ~select ~extend:(account_pages ~pool ~select)
  |> Result.map_error (fun _ -> ())

let routes ?assets ?live ?pool extra =
  let* protected = private_routes ?live ?pool () in
  let provider = page_provider () in
  let bind endpoint = Lifecycle.route endpoint ~provider in
  Web_routes.make ?assets ~bind (protected @ extra)

|app}

let serve_start = {app|type account_listener =
  | Current of P.runtime P.Config.t
  | Mixed of P.runtime P.Config.t
  | Promotion of Account_bootstrap.rehash_config

let account_listener environment accounts = function
  | `V1 -> Ok (Current accounts)
  | `Mixed -> Ok (Mixed accounts)
  | `Promote ->
      let decode uri = Result.map_error (fun _ -> ())
        (Account_bootstrap.rehash_config ~primary:accounts ~uri) in
      let setting = Config.required ~name:"FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL" ~decode in
      let* snapshot = Result.map_error config_error
        (Config.load ~environment ~read:Sys.getenv_opt setting) in
      Ok (Promotion (Config.values snapshot))

let with_accounts ?budgets ~stdenv ~domain_mgr account_listener run =
  let choose local shared = match budgets with None -> local | Some budgets -> shared ~budgets in
  let open Account_bootstrap in
  match account_listener with
  | Current config -> (choose with_live with_shared_live) ~stdenv ~domain_mgr ~config run
  | Mixed config -> (choose with_mixed_passwords with_shared_mixed_passwords) ~stdenv ~domain_mgr ~config run
  | Promotion config -> (choose with_rehash with_shared_rehash) ~stdenv ~domain_mgr ~config run

let with_services ?budgets ~stdenv ~domain_mgr account notes run =
  P.with_pool ~stdenv notes (fun pool ->
    let* () = P.use pool (fun _ -> Ok ()) in
    Ok (with_accounts ?budgets ~stdenv ~domain_mgr account (run pool)))

let serve_registry env listener = function
  | Error () -> prerr_endline "Invalid route registry."; 2
  | Ok registry -> Eio.Switch.run @@ fun sw ->
      match Bootstrap.run_validated ~sw ~net:(Eio.Stdenv.net env)
          ~trace_random:(Eio.Stdenv.secure_random env) ~on_listening listener registry with
      | Ok () -> 0 | Error _ -> prerr_endline "Listener unavailable."; 5

let service_status = function
  | Ok (Ok status) -> status
  | Ok (Error _) | Error _ -> prerr_endline "Account services unavailable."; 5

|app}

let worker_configs = {app|let partition_bindings ~parts account notes =
  let open Account_bootstrap in
  let* accounts = match account with
    | Current config -> Result.map (List.map (fun config -> Current config)) (partition_primary ~parts config)
    | Mixed config -> Result.map (List.map (fun config -> Mixed config)) (partition_primary ~parts config)
    | Promotion config -> Result.map (List.map (fun config -> Promotion config)) (partition_rehash ~parts config) in
  let* notes = Result.map_error (fun _ -> Invalid_configuration) (P.Config.partition_runtime ~parts notes) in
  Ok (List.combine accounts notes)

|app}

let startup ~extensions = {app|let serve port root count password_profile =
  let startup =
    let* port,root = listener_settings port root in
    let* domains = listener_domains count in
|app} ^ (if extensions = [] then "" else {app|    let* () = if Bootstrap.Domains.count domains = 1 then Ok ()
      else fail 2 "invalid_configuration" "This account extension requires one HTTP domain." in
|app}) ^ {app|    let* environment = environment () in
    let* accounts = read_setting environment account_binding in
    let* notes = read_setting environment notes_binding in
    let* account_listener = account_listener environment accounts password_profile in
|app}

let account_config = {app|    if not (P.Config.same_database accounts notes) then
      fail 2 "invalid_configuration" "Account and notes settings require the same database target."
    else
      let parts = Bootstrap.Domains.count domains in
      let* workers = if parts = 1 then Ok None else
        partition_bindings ~parts account_listener notes |> Result.map Option.some
        |> Result.map_error (fun _ ->
          {status=2;code="invalid_configuration";message="Insufficient worker database capacity."}) in
      Ok (port,root,domains,account_listener,notes,workers) in
  match startup with
  | Error issue -> prerr_endline issue.message; issue.status
  | Ok (port,root,domains,account_listener,notes,workers) ->
|app}

let serve_listener = {app|      try Eio_main.run @@ fun env ->
        let stdenv = (env :> Caqti_eio.stdenv) in
        let clock = Eio.Stdenv.mono_clock env in
        match Bootstrap.validate ~clock ~port ~max_connections:32 ~request_timeout:15.
            ~max_body_bytes:65536 ~max_header_bytes:16384 () with
        | Error Bootstrap.Production_listener_disabled -> prerr_endline "Production listener disabled."; 3
        | Error _ -> prerr_endline "Invalid listener configuration."; 2
        | Ok listener ->
            let root = Eio.Path.(Eio.Stdenv.fs env / root) in
            let start () =
              let* assets = Bootstrap.Assets.load_static ~root static_assets |> Result.map_error (fun _ -> ()) in
              let* entry = Framework_view.Asset_manifest.entrypoint (Bootstrap.Assets.manifest assets) ~name:css
                |> Result.map_error (fun _ -> ()) in
              Ok (assets,entry) in
            match start () with
            | Error () -> prerr_endline "The reviewed static asset provider could not start."; 2
            | Ok (assets,entry) ->
|app}

let account_live = {app|                let registry pool live =
                  routes ~assets:entry ~live ~pool (Bootstrap.Assets.routes assets) in
                let domain_mgr = Eio.Stdenv.domain_mgr env in
                match workers with
                | None ->
                    with_services ~stdenv ~domain_mgr account_listener notes (fun pool live ->
                      Ok (serve_registry env listener (registry pool live))) |> service_status
                | Some configs ->
                    match Account_bootstrap.Budgets.create () with
                    | Error _ -> prerr_endline "Account services unavailable."; 5
                    | Ok budgets ->
                        let with_worker worker serve =
                          let account, notes = List.nth configs (Bootstrap.Worker.index worker) in
                          match with_services ~budgets ~stdenv ~domain_mgr account notes (fun pool live ->
                            match registry pool live with
                            | Error () -> Error Account_bootstrap.Invalid_configuration
                            | Ok registry -> Ok (serve ?log_sink:None registry)) with
                          | Ok (Ok ()) -> ()
                          | Ok (Error _) | Error _ -> raise (Bootstrap.Worker_refused Bootstrap.Worker_startup_failed) in
                        Eio.Switch.run @@ fun sw ->
                        match Bootstrap.run_workers_validated ~sw ~env ~domains ~on_listening listener ~with_worker with
                        | Ok () -> 0 | Error _ -> prerr_endline "Listener unavailable."; 5
|app}

let serve_result = {app|      with Eio.Io _ | Unix.Unix_error _ -> prerr_endline "Listener unavailable."; 5

|app}

let registration_commands = {app|  command "registration:key-init" "Exclusively generate a private local registration key." "workspace_write" ~json:false
    Term.(const Registration_bootstrap.initialize_key $ const ());
  write "registration:deliver-once" "Claim one durable job and hand it to explicitly configured local capture." "database_write_local_mail" ~json:false
    ~scope:(`Local "Invalid local registration configuration.")
    (Term.const (fun ~force:_ ~pretend:_ -> Registration_bootstrap.deliver ()));
|app}

let auth_commands = {app|let account_passwords = Arg.(value & opt
  (enum ["v1", `V1; "mixed", `Mixed; "promote", `Promote]) `V1
  & info ["account-passwords"] ~doc:"Select v1, staged mixed-profile reads, or separately provisioned promotion.")

let queue_work name version =
  let worker = binding (Db.Connection_binding.local_runtime ~user:"framework_queue_worker")
    ~name:"queue_worker" "FRAMEWORK_QUEUE_WORKER_DATABASE_URL" in
  emit ~json:false "queue:work" (
    let* environment = environment () in
    let* config = read_setting environment worker in
    let* outcome = with_env (fun stdenv ->
      Result.map_error (fun e -> {status=4;code=Db.Error.code e;message=Db.Error.message e})
        (P.with_pool ~stdenv config (fun pool -> App_jobs.work_once ~pool ~name ~version))) in
    Ok (`Assoc ["outcome", str outcome]))

let commands =
  (if App_jobs.enabled then [
    write "queue:work" "Process one native PostgreSQL job for NAME VERSION." "database_write"
      ~json:false ~scope:(`Local "Native workers require development or test.")
      Term.(const (fun name version ~force:_ ~pretend:_ -> queue_work name version)
        $ argument 0 "NAME" $ Arg.(required & pos 1 (some int) None & info [] ~docv:"VERSION"))
  ] else []) @ [
  listener "serve" "Serve the local development application."
    Term.(const (fun port root domains passwords () -> serve port root domains passwords)
      $ port $ root $ http_domains $ account_passwords);
  write "account:setup" "Provision a local account from private password stdin." "database_write"
    ~json:false ~scope:(`Local "Invalid local account setup input")
    Term.(const (fun address ~force:_ ~pretend:_ -> Account_setup_operator.run address) $ argument 0 "EMAIL");
|app}

let notes_routes ~frontend =
  if not frontend then {app|let static_assets = [css]
let owned_notes = Owner_notes_browser.routes

|app} else {app|let static_assets = [css; Owner_notes_frontend.program; "static/notes.css"]

let owned_notes ~pool ~select ~with_frame ~current =
  let* forms = Owner_notes_browser.routes ~pool ~select ~with_frame ~current in
  let* shell = Owner_notes_frontend.shell () in
  let* data = Owner_notes_frontend.data_route ~pool ~select ~with_frame ~current in
  Ok (shell :: data :: forms)

|app}

let page_registry = {app|let private_pages = [owned_notes]

let account_pages ~pool ~select ~with_frame ~current =
  let rec link acc = function
    | [] -> Ok (List.concat (List.rev acc))
    | page :: rest ->
        let* routes = page ~pool ~select ~with_frame ~current in
        link (routes :: acc) rest in
  link [] private_pages

|app}

let optional_routes extensions =
  if extensions = [] then account_routes else
  let arguments prefix = String.concat "" (List.map (fun (name,_) -> " " ^ prefix ^ name) extensions) in
  let declare (name,module_) =
    Printf.sprintf "    let* %s = %s.routes %s ~select ~with_frame ~current in\n" name module_ name in
  "let private_routes ?live ?pool" ^ arguments "?" ^ " () =\n" ^
  "  let select () response = response in\n  let extend ~with_frame ~current =\n" ^
  "    let* notes = account_pages ~pool ~select ~with_frame ~current in\n" ^
  String.concat "" (List.map declare extensions) ^
  "    Ok (List.concat [notes; " ^ String.concat "; " (List.map fst extensions) ^ "]) in\n" ^
  "  Account_browser.routes_with ~live ~select ~extend |> Result.map_error (fun _ -> ())\n\n" ^
  "let routes ?assets ?live ?pool" ^ arguments "?" ^ " extra =\n" ^
  "  let* protected = private_routes ?live ?pool" ^ arguments "?" ^ " () in\n" ^
  "  let provider = page_provider () in\n  let bind endpoint = Lifecycle.route endpoint ~provider in\n" ^
  "  Web_routes.make ?assets ~bind (protected @ extra)\n\n"

let optional_config extensions =
  if extensions = [] then account_config else
  let tuple = "(port,root,account_listener,notes," ^ String.concat "," (List.map fst extensions) ^ ")" in
  let declare (name,module_) =
    Printf.sprintf {|      let* %s = %s.listener_config ~accounts
        |> Result.map_error (fun _ -> {status=2;code="invalid_configuration";message="Invalid local %s configuration."}) in
|} name module_ name in
  {|    if not (P.Config.same_database accounts notes) then
      fail 2 "invalid_configuration" "Account and notes settings require the same database target."
    else
|} ^ String.concat "" (List.map declare extensions) ^ "      Ok " ^ tuple ^ " in\n" ^
  "  match startup with\n  | Error issue -> prerr_endline issue.message; issue.status\n  | Ok " ^ tuple ^ " ->\n"

let optional_live extensions =
  let args prefix = String.concat "" (List.map (fun (name,_) -> " " ^ prefix ^ name) extensions) in
  let wrap (name,module_) callback =
    Printf.sprintf "                      %s.with_listener env %s (fun %s ->\n%s)\n" module_ name name callback ^
    Printf.sprintf {|                      |> Result.map_error (function
                        | %s.Invalid -> Account_bootstrap.Invalid_configuration
                        | Unavailable -> Services_unavailable)|} module_ ^
    " |> Result.join" in
  Printf.sprintf {|                let run pool live%s =
                  serve_registry env listener (routes ~assets:entry ~live ~pool%s (Bootstrap.Assets.routes assets)) in
                with_services ~stdenv ~domain_mgr:(Eio.Stdenv.domain_mgr env) account_listener notes
                  (fun pool live ->
%s) |> service_status
|} (args "") (args "~") (List.fold_right wrap extensions ("                      Ok (run pool live" ^ args "" ^ ")"))

let recovery_commands = {app|  command "recovery:key-init" "Exclusively generate a private local recovery key." "workspace_write" ~json:false
    Term.(const Recovery_bootstrap.initialize_key $ const ());
  write "recovery:deliver-once" "Claim one durable reset job and hand it to explicitly configured local capture." "database_write_local_mail" ~json:false
    ~scope:(`Local "Invalid local recovery configuration.")
    (Term.const (fun ~force:_ ~pretend:_ -> Recovery_bootstrap.deliver ()));
|app}

let inspect_version ~registration ~recovery =
  if recovery then "12" else if registration then "11" else "7"

let main ~registration ~recovery ~frontend ~online_indexes ~feature_flags =
  let open App_entry_template in
  let extensions = (if registration then ["registration","Registration_bootstrap"] else []) @
    (if recovery then ["recovery","Recovery_bootstrap"] else []) in
  imports ^ common ^ configuration ^ migrations ^
  bindings ^ "let catalog_binding = notes_binding\n" ^ catalog ^ notes_routes ~frontend ^ page_registry ^ optional_routes extensions ^ serve_start ^
  (if extensions = [] then worker_configs else "") ^ startup ~extensions ^ optional_config extensions ^
  serve_listener ^ (if extensions = [] then account_live else optional_live extensions) ^ serve_result ^
  commands_header ~single_domain:(extensions <> []) ~forced:false ~migration:online_indexes ~local:true ^ (if online_indexes then online_index_commands else "") ^
  auth_commands ^ (if registration then registration_commands else "") ^
  (if recovery then recovery_commands else "") ^
  command_report ~online_indexes ^ (inspect_version ~registration ~recovery) ^ command_end ~feature_flags

let quick_start ~registration ~recovery = {|# Authenticated application

Start in the reviewed project root with `dsprout context`. Run `dsprout verify`
for fresh dev and release checks. See `dsprout list` for compiled commands.
Use `dsprout schema inspect-output-v|} ^ inspect_version ~registration ~recovery ^ {| --json` for the compiled manifest format.
See AGENTS.md for registration and bootstrap/owner_notes_browser.ml for
typed forms. Notes allow 160 UTF-8 bytes. Compact forms allow three fields
of 64 bytes each plus _token. Check the note update with
`dsprout --check-recipient-form --extended --field id:19 --field revision:19 --field body:160 --json`.

## Private local setup

Use FRAMEWORK_ENV=development or test on a private PostgreSQL Unix socket.
Database TCP and the production listener are disabled. Keep credentials
separate and set only the bindings a process needs. Use an independent
schema owner for FRAMEWORK_MIGRATION_DATABASE_URL. Give runtime logins
CONNECT only before grants. Remove PUBLIC, inherited and default privileges.

1. Review the compiled migration pins. With operator authorization preview
   `dsprout migrate --pretend --json` and apply reviewed changes with `dsprout migrate --json`.
   After commit_unknown inspect the ledger on a fresh connection before retry.
2. Apply config/account-grants.sql and config/owner-notes-grants.sql as
   migration owner. Scope every repository query to the verified recipient.
   The database role can access other owners' rows directly.
3. Provision with `dsprout account:setup EMAIL`, private password stdin and
   FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL (framework_account_setup).
4. Set FRAMEWORK_ACCOUNTS_DATABASE_URL (framework_account),
   FRAMEWORK_OWNER_NOTES_DATABASE_URL (framework_owner_notes) and
   FRAMEWORK_ASSET_ROOT (absolute public directory). Run `dsprout serve --port PORT`
   and visit /login and /account/notes.

## Native PostgreSQL jobs

Run `dsprout --guide queue`. Review storage order before enabling.
Apply config/native-job-grants.sql and use a separate framework_queue_worker
login through FRAMEWORK_QUEUE_WORKER_DATABASE_URL for `dsprout queue:work NAME 1`.
Grant additional domain privileges only as needed.

Read [operations](OPERATIONS.md) for full setup, optional features and
worker recovery. Review [build security](BUILD.md) before changing pins
or distributing builds. Run framework-policy verify-inputs outside Dune
before trusting a checkout. Never auto-approve changed build inputs.
|}

let readme ~registration ~recovery = {|# Generated authenticated notes application

This optional starter serves owner-private CRUD at /account/notes through the
normal account guard. Configure a private Unix-socket PostgreSQL database with
three separate unprivileged runtime logins named framework_account,
framework_account_setup and framework_owner_notes. Use an independent migration
login and separate runtime, setup and migration credentials. Database TCP and
the production listener are disabled.

## Check recipient forms before building

Run `dsprout --check-recipient-form --json` to inspect limits offline.
For an update with a combined selector, check the proposed declaration with

```sh
dsprout --check-recipient-form --field key:41 --field title:64 --field stage:5 --json
```

The URL-encoded `recipient_change` and `protected_form` APIs accept at most 3
distinct application fields, plus the framework's reserved `_token`. Names
use 1–32 lowercase ASCII letters or underscores. Each decoded application value
is limited to 64 bytes before trimming, even if the database allows more.
The entire encoded body is limited to 4096 bytes. A fourth field or oversized
value can cause HTTP 422 before your handler runs. Validate both components
of a combined selector and keep owner and revision checks in the repository.
The command checks the supplied declaration only. It does not read source or
form data. Login, multipart and JSON have separate contracts.

The notes page uses `Account_service.Input.declared_form` for note bodies
of up to 160 UTF-8 bytes. Register typed handlers with `Account_page.form_post`.
Each declared value is bounded
to 256 UTF-8 bytes, eight values to 2048 bytes and the encoded request
to 8192 bytes including CSRF. Check with
`dsprout --check-recipient-form --extended --field id:19 --field revision:19 --field body:160 --json`.

|} ^ (if registration || recovery then
    "The linked account extensions require one HTTP domain. Serve defaults to one.\n"
  else {|Use `serve --http-domains N` to select one to four serving domains (default one).
The account and notes pools each split their own four connections and sixteen
waiting slots across the serving domains. Earlier domains receive the remainder.
All domains share admission for one active password operation and two waiting,
and for one active token operation and eight waiting.
|}) ^ {|
Run the application with inspect --json to view the compiled declarations.
Use schema --json to list the embedded output contracts or
schema inspect-output-v|} ^ (inspect_version ~registration ~recovery) ^ {| --json to read the inspection contract.
Check a reviewed migration pin offline with verify
--expect-migration-version VERSION --expect-checksum SHA256 --json.
Run migrate --pretend --json with your migration binding
to review the schema, then apply with migrate --json. As the migration owner,
apply config/account-grants.sql and config/owner-notes-grants.sql. Give the three
runtime roles database CONNECT only, and keep PUBLIC, inherited privileges and
default grants off these account and private note tables.

Register a new database read in bootstrap/main.ml with read, and a new write
with write and the registry's migration_previewed or local selector (migration
too when the online index writes are selected); a local selector refuses
production before the body runs, with or without a grant. In production every
other database read and write needs --grant FILE, an operator grant issued for
that exact invocation. The declared effect kind, the selector chosen and a body
that honours --force and --pretend are reviewed source.

Set FRAMEWORK_ENV=development (or test). Provision a local account with the
account:setup EMAIL command and FRAMEWORK_ACCOUNT_SETUP_DATABASE_URL. Supply
exact password bytes through a private descriptor or a no-echo prompt, with
no trailing newline. For example, after building:

    python3 -c 'import getpass, sys, warnings; warnings.simplefilter("error", getpass.GetPassWarning); sys.stdout.buffer.write(getpass.getpass().encode("utf-8"))' |
      dsprout account:setup first@example.test

If account:setup reports an unknown outcome (exit 4), open a fresh independently
authorized database connection before making another provisioning decision.
On the same configured database, inspect only whether the canonical account
already exists and its current active state. Keep the address, verifier,
password, session values and database URLs out of logs. A present account does
not establish the outcome of the original request. If the account is absent,
confirm the target and concurrent operator activity before authorizing a new
attempt.

Run serve --port 8080 with FRAMEWORK_ACCOUNTS_DATABASE_URL and
FRAMEWORK_OWNER_NOTES_DATABASE_URL. The owner-notes role is distinct from
the login role. Open /login and then /account/notes in the same trusted,
local browser profile. Configure FRAMEWORK_ASSET_ROOT to the generated public
directory or installed package asset directory.

Password verification uses the three-pass v1 profile by default. To roll out
four-pass verifiers, start every account listener with
serve --account-passwords=mixed. Mixed mode reads both profiles and leaves
verifiers in place. Retain a mixed-compatible build for rollback.

To authorize promotion, provision the separate private framework_account_rehash
login with database CONNECT, and have the migration owner apply the reviewed
config/account-rehash-grants.sql. This file is separate from the compiled
migrations and ordinary grants. Set FRAMEWORK_ACCOUNTS_REHASH_DATABASE_URL to
the same database and socket under the dedicated login. Opt in with
serve --account-passwords=promote only after all account listeners can read v2.
The promotion login carries credential-changing authority. Keep it in reviewed
bootstrap, separate from setup, recovery, enrollment and notes credentials.
Stop promotion by returning the listener to mixed mode. Setup, registration
and reset continue to write v1.

Use make:package:preview NAME --json to inspect a standalone pure view
extension before creating it with make:package. Review and register the
installed package explicitly with the view library and policy inventory.

Use make:resource:preview NAME --type TYPE --json to review typed JSON:API
projection source before creation with make:resource. Add one --field FIELD
for each authorized text attribute. Register the source and route explicitly.

Use make:policy:preview NAME --json, then make:policy NAME --json for a
reviewed owner policy under app/policies. Register that module explicitly
with the authenticated bootstrap or a private authorization library.
Bind it through a named protected route and a repository lookup scoped to
the verified owner. The generator creates no routes or grants.

## Native PostgreSQL jobs

Use `dsprout --guide account` for a combined page, repository and role reference.
Run `dsprout --guide queue --json` for the short integration contract.
In `app/jobs/app_jobs.ml` replace the empty native list with a declaration
and its registration. The following example records only the built-in receipt.

```ocaml
let refresh = Queue_native.job ~name:"refresh" ~version:1
  ~handle:(fun _access ~operation_id:_ ~job_id:_ -> Ok ())
let native = [refresh]
```

Use the supplied Postgres.Work access for typed database effects. The worker
commits those changes with the receipt. Do not perform external I/O. The
versioned name (name:version) must fit 32 ASCII bytes. Keep old versions while
jobs reference them. No automatic pruning is configured. The queue holds up
to 4096 physical rows including completed jobs.

In reviewed repository code, before other domain locks and outside an active
Work.with_access callback, use

```ocaml
let* job_id = App_jobs.dispatch ~pool ~work App_jobs.refresh ~operation_id in
Postgres.Work.with_access ~pool work (fun access -> save access job_id)
```

Here save is your domain write and work is the current unit of work.
A stable operation_id is 32 lowercase hex characters unique across jobs.
The provisional job_id becomes durable only on commit. Propagate errors,
including duplicate-operation Conflict. App_jobs.dispatch_now ~pool is
standalone. Use App_jobs.status ~pool with the same job and operation ID
to reconcile uncertain commits. Do not retry blindly.

Check `inspect --json` for the job, storage migration and worker. Review the
storage version in database/migrations/app_migrations.ml before first use.
On already migrated applications select an unused version after the applied
prefix. Keep storage in the manifest when retiring the final job. Preview
and apply the migrations with normal operator approval. Provision the private
socket role framework_queue_worker. Apply config/native-job-grants.sql as
migration owner, plus minimal handler-specific domain grants. Run
`queue:work refresh 1` with FRAMEWORK_QUEUE_WORKER_DATABASE_URL and
FRAMEWORK_ENV=test or development. Each invocation claims at most one job.
A failed effect can be reclaimed after lease expiry, up to three attempts.

Read an effect receipt inside an existing authorized Work.with_access callback
with `App_jobs.receipt_present access App_jobs.refresh ~operation_id ~job_id`.
Pass the stored job ID from the owner-scoped row and the same operation ID.
This returns a boolean result. Propagate missing or mismatched intent errors.
An absent receipt alone does not distinguish waiting from exhaustion.

## Advanced declarations

For typed jobs, preview source with dsprout make:job:preview NAME --job-version VERSION
and choose --chain-step for an ordered chain step or callback, or --batch-job
for a batch member or callback. Use --queue NAME for a named standalone job,
--routed-chain-step with --queue NAME for a named chain member or callback, or
--routed-batch-job with --queue NAME for a named batch member or callback.
Choose one mode per declaration. Create it with dsprout make:job using the same
arguments. Register the reviewed module in app/jobs/dune, record that file's
new digest in policy-inputs.b2 and bind its handler in App_jobs.registry
before building and checking inspect --json.

The starter has no shared notes commands. The reviewed repository derives
ownership from the live account grant inside each transaction. The same
role can see all rows by direct SQL, so keep database credentials and
reviewed bootstrap under operator control. |} ^ (if registration then "The app supports local provisioning and verified enrollment." else
    "The app uses local provisioning;\nregistration and mail delivery are optional extensions.") ^ {|
|}

let registration_dependencies = [
  "framework-account-registration","0.1.0~dev"; "framework-mail","0.1.0~dev";
]

let registration_files = ["m20261204100003_create_account_registration";
                          "m20261204100004_add_registration_admission"]

let registration_readme = {|
## Local self-registration

This profile links /register and /verify-email. Start at /login to obtain an
anonymous session. A person requests enrollment with an email, then enters the
mailed code and chooses a password at /verify-email. Ordinary sign-in remains
available for separately provisioned accounts.

Provision framework_account_registration and framework_registration_worker as
distinct private-socket PostgreSQL logins on the application database. Apply
the two registration migrations and the registration and worker SQL grants.
The worker cannot insert accounts or change credentials. The application
listener never opens a mail sender.

Set FRAMEWORK_REGISTRATION_KEY_FILE to a canonical absolute file path inside a
directory owned by the operator with permissions 0700. Run registration:key-init
once to generate the 32-byte key without printing it. The file is exclusive
with permissions 0600. All registration listeners and workers use the same
file contents. Keep it private and stable while jobs are pending.

For serve, add FRAMEWORK_REGISTRATION_DATABASE_URL (the registration role),
FRAMEWORK_REGISTRATION_KEY_FILE and FRAMEWORK_REGISTRATION_FROM (a local
test mailbox). Start an independently authorized delivery process only when
needed. registration:deliver-once takes FRAMEWORK_REGISTRATION_WORKER_DATABASE_URL
and the same key/from settings. It also requires
FRAMEWORK_REGISTRATION_LOCAL_CAPTURE (an absolute path to a trusted, owned local
capture executable) and FRAMEWORK_REGISTRATION_CAPTURE_DIR (an owned private
working directory). It claims at most one durable job, then invokes the
existing bounded sendmail-compatible adapter on the fixed capture executable.
Configure a local capture that makes no network calls. No transport is selected
unless the worker command is explicitly invoked with this configuration.

Both commands require development or test. A delivery outcome reported as
unknown requires fresh authorized inspection; the worker does not replay that
claim. A fresh browser request can supersede an earlier code. Handle captured
messages as bearer credentials and keep them out of logs.
|}

let frontend_readme = {|
## Same-origin notes frontend

Serve the application and open /notes-app. Sign in through /login. The client
loads the account's notes from the fixed JSON:API route /account/notes/data.
It uses the existing protected form routes for create, update and delete.
The session cookies stay HttpOnly. The client reads the CSRF field from the
same-origin form response and never persists it in browser storage.

The editable ES module and stylesheet are in public/static. The OCaml
listener snapshots and serves these reviewed assets. No frontend package
manager or separate server is needed. A changed sign-in clears the old workspace and its drafts.
An uncertain write disables changes until an explicit Reload notes. Review
the refreshed state before submitting another change. The
server-rendered page remains available at /account/notes.
|}

let recovery_files = ["m20261204100000_create_account_recovery";
                      "m20261204100001_add_recovery_mail_outbox";
                      "m20261204100002_add_account_recovery_admission"]

let recovery_readme = {|
## Local account recovery

Begin at /login to establish a protected anonymous browser session. Open
/forgot-password to request a reset and /reset-password to submit the received
code and a replacement password. The request response is the same for known
and unknown accounts. A successful reset invalidates prior sign-in sessions.
The code expires after fifteen minutes and is consumed when used.

Use two independent private Unix-socket PostgreSQL logins named
framework_account_recovery and framework_recovery_worker. Apply the three
recovery migrations and the two recovery grant files under config/. The
delivery worker cannot issue tokens or change credentials.

Set FRAMEWORK_RECOVERY_KEY_FILE to a canonical absolute path inside a directory
you own with mode 0700. Run recovery:key-init to exclusively create the
mode-0600 key. The listener and the worker use the same private key file.
The listener additionally uses FRAMEWORK_RECOVERY_DATABASE_URL on the same
database as accounts. Keep worker credentials and capture settings out of
the listener environment.

For one explicit recovery:deliver-once turn, set FRAMEWORK_RECOVERY_WORKER_DATABASE_URL,
FRAMEWORK_RECOVERY_FROM (a local test mailbox), FRAMEWORK_RECOVERY_LOCAL_CAPTURE
(an absolute path to a reviewed, owned local capture executable) and
FRAMEWORK_RECOVERY_CAPTURE_DIR (an owned private directory). Configure a local
capture executable without network access. Use only test or development
mode. Treat captured mail as a bearer credential and keep it out of logs.
An unknown delivery outcome requires fresh authorized inspection before
another action. A new browser request can supersede an earlier reset code.
|}

let native_jobs = {|
(* Define reviewed PostgreSQL handlers here. Add each job once to native.
   Handler writes and the receipt commit together. No external I/O.
   See OPERATIONS.md for dispatch and worker setup. *)
let native : Queue_native.job list = []
let enabled = match native with [] -> false | _ -> true
let dispatch = Queue_native.dispatch native
let receipt_present = Queue_native.receipt_present native
let dispatch_now = Queue_native.dispatch_now native
let status = Queue_native.status native
let work_once = Queue_native.work_once native
let declarations : Queue_bootstrap.declaration list = []
let bindings : Queue_bootstrap.binding list = []
let registry = Queue_native.registry native declarations bindings
|}

let stable ~registration ~recovery ~frontend =
  let filenames = ["m20261204010000_create_account_login";
                   "m20261204035959_add_recipient_session_lock";
                   "m20261205020000_create_owner_notes"] in
  let filenames = List.sort String.compare (filenames @
    (if registration then registration_files else []) @ (if recovery then recovery_files else [])) in
  let migration_dune = Printf.sprintf {|(library
 (name app_migrations)
 (wrapped false)
 (modules app_migrations %s)
 (libraries framework-db framework-migrate app_jobs framework-queue.native))
|} (String.concat " " filenames) in
  let migration_manifest = {|(* For an existing deployment choose an unused version after every applied
   migration before first enabling jobs. Never change it once applied.
   Keep retain_storage true when retiring the last registered job. *)
let retain_storage = false
let with_native_storage entries =
  let module M = Framework_migrate.Migration in
  if not (App_jobs.enabled || retain_storage) then entries else
  let storage = M.create ~version:"20261205020001" ~name:"create_native_jobs"
    ~up:Queue_native.schema ~down:None in
  let rec insert = function
    | x :: xs when M.version x < M.version storage -> x :: insert xs
    | rest -> storage :: rest in
  insert entries

let manifest = Framework_migrate.Migration.manifest @@ with_native_storage [
|} ^
    String.concat "" (List.map (fun name -> "  " ^ String.capitalize_ascii name ^ ".migration;\n") filenames) ^
    "]\n" ^ {|
(* Keep the released prefix checksum independent of the compiled manifest. *)
let initial_snapshot =
  Framework_migrate.Snapshot.create ~name:"initial_accounts"
    ~prefix:["20261204010000", "4d18d3f8ab8d81bbbeff07c451194bed014d29623bdaca7e997733a17513acc5"]
    ~actions:(Framework_migrate.Migration.up M20261204010000_create_account_login.migration)

let snapshots = Framework_migrate.Snapshot.catalog [initial_snapshot]
|} in
  let repository_dune = {|(library
 (name app_repository)
 (wrapped false)
 (modules owner_notes)
 (libraries framework-core framework-auth.service framework-db app_jobs))
|} in
  let home = {|let link path label =
  let open Framework_view.View in
  match Framework_core.Safe_url.of_string path with
  | Ok url -> a url ~label
  | Error _ -> text label

let render assets title =
  let open Framework_view.View in
  page ~title ?assets [
    h1 [text title];
    p [link "/login" "Sign in"; text " · "; link "/account/notes" "Private notes"|} ^
    (if recovery then {|; text " · "; link "/forgot-password" "Forgot password"; text " · "; link "/reset-password" "Enter reset code"|} else "") ^ {|];
  ]
|} in
  let source = List.filter (fun (path,_) ->
    not (String.starts_with ~prefix:"app/jobs/" path) && path <> "README.md" && path <> "resources/views/home_page.ml" && path <> "resources/views/dune" && not (String.starts_with ~prefix:"database/" path) &&
    not (String.starts_with ~prefix:"app/repositories/" path)) App_template.stable in
  let extra = if registration then App_registration_sources.reviewed else [] in
  let extra = extra @ (if recovery then App_recovery_sources.reviewed else []) @
    (if registration || recovery then App_local_mail_sources.reviewed else []) in
  let readme = readme ~registration ~recovery ^ (if registration then registration_readme else "") ^
    (if recovery then recovery_readme else "") ^ (if frontend then frontend_readme else "") in
  let frontend_files = if frontend then App_frontend_sources.reviewed else [] in
  source @ App_auth_sources.reviewed @ extra @ frontend_files @ [
    "app/jobs/dune", {|(library
 (name app_jobs)
 (wrapped false)
 (modules app_jobs)
 (libraries framework-db framework-queue.native framework-queue.bootstrap framework-queue.declaration))
|};
    "app/jobs/app_jobs.ml",native_jobs;
    "README.md",quick_start ~registration ~recovery;
    "OPERATIONS.md",readme;
    "BUILD.md",App_template.pins_readme;
    "resources/views/home_page.ml",home;
    "resources/views/dune",App_template.views_dune " framework-core";
    "database/migrations/dune",migration_dune;
    "database/migrations/app_migrations.ml",migration_manifest;
    "app/repositories/dune",repository_dune;
  ]
