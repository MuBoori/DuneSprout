open Cmdliner

type failure = {status:int; code:string; message:string}
let fail status code message = Error {status;code;message}
let marker = ".framework-generated"

let valid name =
  let letter = function 'a'..'z' -> true | _ -> false in
  let slug_char = function 'a'..'z' | '0'..'9' | '-' -> true | _ -> false in
  let size = String.length name in
  size >= 1 && size <= 40 && letter name.[0] && name.[size-1] <> '-' &&
  String.for_all slug_char name && List.for_all ((<>) "") (String.split_on_char '-' name)

let schema_source ~inspect_version ~online_indexes ~feature_flags =
  let entries = List.map (fun (id, source) -> Printf.sprintf "  (%S, %S);\n" id source)
    (List.filter (fun (id,_) ->
      (id <> "migrate-index-output-v1" || online_indexes) &&
      (not (String.starts_with ~prefix:"inspect-output-" id) ||
       id = "inspect-output-v13" || id = "inspect-output-v14" || id = "inspect-output-v15" ||
       id = "inspect-output-v16" || id = "inspect-output-v17" ||
       id = "inspect-output-v18" || id = "inspect-output-v19" || id = "inspect-output-v20" ||
       id = "inspect-output-v21" || id = "inspect-output-v22" || id = "inspect-output-v23" || id = "inspect-output-v24" || id = "inspect-output-v25" ||
       (feature_flags && id = "inspect-output-v26") || id = "inspect-output-v27" || id = "inspect-output-v28" || id = "inspect-output-v" ^ inspect_version)) App_cli_schemas.documents) in
  "(* Reviewed output contracts embedded by dsprout. *)\nlet documents = [\n" ^
    String.concat "" entries ^ "]\n"

let index_readme = {app|
## Concurrent indexes

`bootstrap/online_index_plans.ml` is the reviewed online index registry.
Register typed `Framework_migrate.Migrator.Online.plan` values made from
`Framework_db.Schema.Index` descriptors. Its initial list is empty.
These plans are separate from transactional migration history.

Use `migrate:index-plans --json` and `inspect --json` offline. Use
`schema migrate-index-output-v1 --json` for the compiled result contract.
Use the dedicated migration owner and private Unix socket. After separate
authorization, inspect the plan on the target with `migrate:index NAME --pretend --json`
and apply only with the exact `--expect-checksum SHA256`. Production writes
also require `--force`. After interruption, use `migrate:index-status NAME --json`
on a fresh connection. Reconcile only the inspected attempt and OID or verified
absence using `migrate:index-recover`. The runner never retries or drops an index.
|app}

let plan ~authenticated ~registration ~recovery ~frontend ~online_indexes ~templates ~feature_flags name =
  let local_mail = registration || recovery in
  let dependency_pins,stable,entry =
    if authenticated then
      App_template.dependencies @ App_auth_template.dependencies @
      (if registration then App_auth_template.registration_dependencies else []) @
      (if recovery then ["framework-account-recovery","0.1.0~dev"] else []) @
      (if recovery && not registration then ["framework-mail","0.1.0~dev"] else []),
      App_auth_template.stable ~registration ~recovery ~frontend, App_auth_template.main ~registration ~recovery ~frontend ~online_indexes ~feature_flags
    else App_template.dependencies,App_template.stable,App_entry_template.main ~online_indexes ~feature_flags in
  let dependency_pins =
    if authenticated || online_indexes then ("base-unix", "base") :: dependency_pins
    else dependency_pins in
  let dependency_pins, stable = if templates then
    (("framework-view-compiler", "0.1.0~dev") :: dependency_pins,
     App_template.compiled_views ~authenticated ~recovery stable)
    else dependency_pins, stable in
  let dependency_pins, stable = if feature_flags then
    (("framework-flags", "0.1.0~dev") :: dependency_pins,
     List.map (fun (path, text) -> path, if path = "README.md" then text ^ {|
## Feature flag declarations

Register the same checked catalog used by your application in
`bootstrap/app_flags.ml` with `Some (Flag_bootstrap.catalog declarations)`.
Run `inspect --json` and `schema inspect-output-v26 --json` to read the
compiled declarations. The default empty registration retains the previous
inspect manifest. The generated bootstrap opens no feature store.
|} else text) stable)
    else dependency_pins, stable in
  let opam = App_template.opam ~build_tools:["framework-view-compiler"] in
  let package = "app-" ^ name in
  let pins = List.fold_left (fun pins ((dependency,_) as pin) ->
    if List.mem_assoc dependency pins then pins else pin :: pins)
    dependency_pins App_lock.qualified |> List.sort Stdlib.compare in
  (* (lang dune 3.20) enables cram tests: Dune would run any *.t file or
     *.t/run.t as shell commands on dune runtest. The pinned project file
     disables them (verify-inputs and the gates also refuse such entries). *)
  let root = Printf.sprintf "(lang dune 3.20)\n(name %s)\n(implicit_transitive_deps false)\n(cram disable)\n" package in
  let modules = " (modules main project_docs cli_schemas catalog_report migration_status snapshot_report route_report schema_selection" ^
    (if feature_flags then " app_flags" else "") ^
    (if authenticated then " account_page owner_notes_browser account_setup_operator" else "") ^
    (if registration then " registration_bootstrap" else "") ^
    (if recovery then " recovery_bootstrap" else "") ^
    (if local_mail then " local_mail_bootstrap" else "") ^
    (if frontend then " owner_notes_frontend" else "") ^
    (if online_indexes then " online_index_plans online_index_commands" else "") ^ ")\n" in
  let libraries = if authenticated then
    " framework-auth.browser framework-auth.bootstrap framework-auth.service framework-auth.model framework-auth.credentials framework-http.internal framework-crypto framework-crypto.bootstrap unix"
    else if online_indexes then " unix" else "" in
  let libraries = libraries ^ (if registration then
    " framework-account-registration framework-account-registration.browser framework-auth.registration"
    else "") in
  let libraries = libraries ^
    (if recovery then " framework-account-recovery framework-account-recovery.browser framework-auth.recovery" else "") ^
    (if local_mail then " framework-auth.admission framework-mail framework-mail.bootstrap" else "") in
  let libraries = libraries ^ (if feature_flags then " framework-flags framework-flags.bootstrap framework-flags.discovery" else "") in
  let frontend_assets = if frontend then
    "\n        (../public/static/notes.js as public/static/notes.js)\n        (../public/static/notes.css as public/static/notes.css)"
    else "" in
  let example_migration = if authenticated then "m20261204010000_create_account_login.ml"
    else "m20261205000001_create_notes.ml" in
  let docs_rule = Printf.sprintf {|(rule
 (target project_docs.ml)
 (action (with-stdout-to %%{target}
  (run %%{exe:../tools/embed_docs.exe}
    conventions %%{dep:../AGENTS.md} workflow %%{dep:../README.md}
    public_route %%{dep:../routes/web_routes.ml}
    typed_migration %%{dep:../database/migrations/%s}))))
|} example_migration in
  let main = Printf.sprintf {|(library
 (name chain_catalog)
 (modules chain_catalog)
 (libraries app_jobs framework-queue.producer))
(executable
 (name main)
 (public_name %s)
 (package %s)
%s (link_deps ../resources/views/policy.checked ../routes/policy.checked)
 (libraries app_config app_routes app_repository app_migrations app_jobs chain_catalog framework-db framework-db.scaffold framework-policy.scaffold framework-policy.package-scaffold framework-http.scaffold framework-migrate
    framework-queue.bootstrap framework-queue.scaffold framework-queue.discovery
    framework-core framework-view framework-http framework-http.bootstrap framework-audit.command framework-audit.grant app_audit_store
    cmdliner yojson eio eio_main caqti-eio%s))
(install
 (package %s)
 (section share)
 (files (../public/static/app.css as public/static/app.css)%s))
|} package package modules libraries package frontend_assets in
  let reviewed = List.filter (fun (path, _) ->
    online_indexes || path <> "bootstrap/online_index_commands.ml") App_common_sources.reviewed in
  let stable = if not online_indexes then stable else
    ("bootstrap/online_index_plans.ml",
      "(* Register reviewed typed concurrent-index plans here. *)\nlet plans : Framework_migrate.Migrator.Online.plan list = []\n") ::
    List.map (fun (path, contents) ->
      path, if path = "README.md" then contents ^ index_readme else contents) stable in
  let stable = List.map (fun (path, contents) ->
    path, if path = "dune" then contents ^ App_template.install_gates package else contents) stable in
  let files = [
    marker, "";
    "dune-project", root;
    package ^ ".opam", opam dependency_pins;
    package ^ ".opam.locked", opam pins;
    "config/project_identity.ml", Printf.sprintf "let name = %S\nlet version = %S\n" name App_template.version;
    "bootstrap/dune", main ^ docs_rule;
    "tools/dune", "(executable (name embed_docs) (modules embed_docs))\n(executable (name verify_summary) (modules verify_summary) (libraries yojson))\n";
    "tools/verify_summary.ml", App_template.verify_summary;
    "database/audit/dune", App_template.audit_store_dune;
    "database/audit/app_audit_store.ml", App_template.audit_store;
    "bootstrap/main.ml", entry;
    "bootstrap/chain_catalog.ml", {|(* Compile reviewed named chain plans from the linked job registry. *)
let registrations _ = Ok []

let load jobs =
  Result.bind (registrations jobs) (Queue_producer.Chain.Catalog.create jobs)
|};
    "bootstrap/cli_schemas.ml", schema_source ~online_indexes ~feature_flags ~inspect_version:(App_auth_template.inspect_version ~registration ~recovery);
  ] @ (if feature_flags then ["bootstrap/app_flags.ml", {|(* Register the checked catalog shared with the application bootstrap. *)
let catalog : (Flag_bootstrap.catalog, Framework_flags.error) result option = None
|}] else []) @ reviewed @ stable in
  (* Pin every generated Dune build file and every tools/ file (the
     sources of the program bootstrap/dune runs during the build; each can
     run code during the build), the root package file and its lock file
     (the reviewed switch). *)
  let pinned = (package ^ ".opam") :: (package ^ ".opam.locked") ::
    List.filter_map (fun (path, _) ->
      if App_template.build_file path || App_template.build_tool path then Some path else None) files in
  let pins = List.map (fun path ->
    Printf.sprintf "%s  %s\n" (Digest.BLAKE512.to_hex (Digest.BLAKE512.string (List.assoc path files))) path)
    (List.sort String.compare pinned) in
  let files = List.map (fun (path, contents) ->
    path, if path = "README.md" && not authenticated then contents ^ App_template.pins_readme else contents) files in
  List.sort Stdlib.compare ((App_template.pin_manifest, String.concat "" pins) :: files)

let destination_exists =
  fail 3 "destination_exists" "Destination exists. Inspect it or choose a fresh name."

let publish name files =
  match Workspace_tree.publish ~name ~marker files with
  | Ok () -> Ok ()
  | Error Workspace_tree.Unsafe_parent ->
      fail 2 "unsafe_parent" "Run inside a directory you own that other users cannot write."
  | Error Workspace_tree.Exists -> destination_exists
  | Error Workspace_tree.Interrupted ->
      fail 5 "publication_interrupted" "Publication could not be confirmed. Inspect the retained directory and completion marker before retrying under a fresh name."
  | Error Workspace_tree.Unavailable ->
      fail 5 "workspace_unavailable" "The destination could not be reserved."

let render ~json operation result =
  let code, fields = match result with
    | Ok data -> 0, ["ok",`Bool true;"data",data]
    | Error f -> f.status, ["ok",`Bool false;"error",`Assoc ["code",`String f.code;"message",`String f.message]] in
  if json then print_endline (Yojson.Basic.to_string (`Assoc (["schema_version",`Int 1;"operation",`String operation] @ fields)))
  else (match result with
    | Error f -> prerr_endline f.message
    | Ok data -> print_endline (Yojson.Basic.pretty_to_string data));
  code

let run name authenticated registration recovery frontend online_indexes templates feature_flags preview json =
  let operation = if preview then "make:application:preview" else "make:application" in
  let result =
    if not (valid name) then
      fail 2 "invalid_application_name" "Use 1–40 lowercase ASCII letters, digits and single hyphens, starting with a letter."
    else if registration && not authenticated then
      fail 2 "invalid_profile" "Registration requires --authenticated."
    else if recovery && not authenticated then
      fail 2 "invalid_profile" "Recovery requires --authenticated."
    else if frontend && not authenticated then
      fail 2 "invalid_profile" "The notes frontend requires --authenticated."
    else
      let files = plan ~authenticated ~registration ~recovery ~frontend ~online_indexes ~templates ~feature_flags name in
      let details = ["application",`String name; "destination",`String name] in
      if preview then Ok (`Assoc (details @ ["files",`List (List.map (fun (path,content) ->
        `Assoc ["path",`String path;"content",`String content]) files)]))
      else Result.map (fun () -> `Assoc (details @ ["complete",`Bool true])) (publish name files) in
  render ~json operation result

module Form = Framework_core.Recipient_form

let form_declaration ~extended fields =
  let ( let* ) = Result.bind in
  let module E = Form.Extended in
  let max_fields, max_value_bytes, max_body_bytes =
    if extended then E.max_fields, E.max_value_bytes, E.max_body_bytes
    else Form.max_fields, Form.max_value_bytes, Form.max_body_bytes in
  let oversized () = fail 2 "value_too_large" (Printf.sprintf
    "Each decoded application value may use at most %d bytes before trimming." max_value_bytes) in
  let malformed () =
    fail 2 "invalid_field_spec" "Use --field NAME:BYTES with a decimal byte limit, not a form value." in
  let rec parse names = function
    | [] -> Ok names
    | field :: rest ->
        match String.split_on_char ':' field with
        | [name; size] when size <> "" && String.for_all (function '0'..'9' -> true | _ -> false) size ->
            (match int_of_string_opt size with
             | None -> malformed ()
             | Some n when n > max_value_bytes -> oversized ()
             | Some n -> parse ((name,n) :: names) rest)
        | _ -> malformed () in
  let* fields = parse [] fields in
  let checked =
    if extended then Result.map ignore (E.declare fields)
    else Result.map_error (fun e -> E.Name e) (Form.check_names (List.map fst fields)) in
  match checked with
  | Error E.Invalid_size -> oversized ()
  | Error (E.Name Too_many_fields) ->
      fail 2 "too_many_fields" (Printf.sprintf
        "Use at most %d application fields. The framework supplies %s separately." max_fields Form.csrf_field)
  | Error (E.Name Reserved_name) ->
      fail 2 "reserved_field" (Form.csrf_field ^ " is reserved for the framework.")
  | Error (E.Name Duplicate_name) -> fail 2 "duplicate_field" "Declare each application field once."
  | Error (E.Name Invalid_name) ->
      fail 2 "invalid_field_name" (Printf.sprintf
        "Use 1–%d lowercase ASCII letters or underscores in each field name." Form.max_name_bytes)
  | Ok () ->
      let total = if extended then ["max_total_value_bytes", `Int E.max_total_value_bytes] else [] in
      Ok (`Assoc ["field_count", `Int (List.length fields);
                  "limits", `Assoc (total @ [
                    "max_fields", `Int max_fields;
                    "max_name_bytes", `Int Form.max_name_bytes;
                    "max_value_bytes", `Int max_value_bytes;
                    "max_body_bytes", `Int max_body_bytes;
                    "name_pattern", `String "^[a-z_]+$";
                    "reserved", `List [`String Form.csrf_field]])])

(* Static navigation only. Installed starters may have different registrations.
   Keep each response bounded and independent of project files or credentials. *)
let guide topic =
  let section key text = key, `String text in
  let result sections = Ok (`Assoc (section "topic" topic :: sections)) in
  match topic with
  | "account" -> result [
      section "page" "Open Account_page. Use terminal to map DB errors (Not_found to 403, Conflict to 409). field takes a parser returning option and rejects None with 422. text name caption and hidden name int64 return result. render returns Ok (paragraphs,actions). See bootstrap/owner_notes_browser.ml.";
      section "repository" "G = Account_service.Recipient. G.access_owned ~pool grant (fun a owner -> ...) runs authorized queries. For multiple phases use G.run_owned ~pool grant (fun work owner -> ...) and W.with_access ~pool work per phase. Bind owner on every query. Lock held through commit. Return errors to roll back. Use G.read G.grant for reads and G.change G.grant for writes.";
      section "queries" "W = Postgres.Work, O = Schema.Owner_scoped, Q = Query. Use W.find a (O.count t) owner, W.collect a (O.select t row ~limit) owner for (id,fields) list, W.find_opt a (O.find t row) (owner,id) for fields option. row = Q.field c or Q.pair rows. W.find a (O.insert c) (owner,value) or W.find a (O.insert_pair c d) (owner,(x,y)) returns id. W.exec a (O.compare_and_set c) ((owner,id),(expected,replacement)) handles NULL. Require one affected row. Prebuild queries once.";
      section "jobs" "In app/jobs/app_jobs.ml define let refresh = Queue_native.job ~name:\"refresh\" ~version:1 ~handle and let native = [refresh]. handle access ~operation_id ~job_id returns Ok () for receipt alone. No external I/O. Use stable globally unique 32 lowercase hex operation_id. Store the returned int64 ID in the same transaction. Successful work commits one receipt. Retain evidence (4096 jobs including completed).";
      section "setup" "README.md lists bindings and grants. Use framework_owner_notes for owner repositories and submission. Grant only required columns and sequence USAGE. For queue:work refresh 1 use FRAMEWORK_QUEUE_WORKER_DATABASE_URL with framework_queue_worker."
    ]
  | "queue" -> result [
      section "authenticated" "New authenticated starters include App_jobs. In app/jobs/app_jobs.ml define let refresh = Queue_native.job ~name:\"refresh\" ~version:1 ~handle and set let native = [refresh]. No Dune edits for inline jobs. Check inspect --json for jobs, create_native_jobs and queue:work.";
      section "handler" "handle access ~operation_id ~job_id returns (unit, Framework_db.Error.t) result. Use only typed Postgres.Work queries on this access. A successful handler and unique receipt commit together. Store application data separately and link by job_id. No external effects.";
      section "dispatch" "In a reviewed repository use App_jobs.dispatch ~pool ~work App_jobs.refresh ~operation_id before other domain locks, outside Work.with_access. Use the provisional int64 job ID in the same transaction. Domain failure must roll back the unit. Use a stable globally unique 32-character lowercase hex operation_id. Within Work.with_access use App_jobs.receipt_present access App_jobs.refresh ~operation_id ~job_id on an authorized row for (bool, Error.t) result. Propagate mismatches. Standalone dispatch_now owns its transaction. Reconcile uncertain outcomes with App_jobs.status.";
      section "setup" "Review migration order before applying. Apply config/native-job-grants.sql for framework_owner_notes and separate framework_queue_worker. Grant only the additional domain columns required by the handler. Run queue:work refresh 1 with FRAMEWORK_QUEUE_WORKER_DATABASE_URL on a private socket in test or development. One claim per invocation.";
      section "advanced" "Manual make:job:preview and make:job remain available for other profiles or codecs. For Queue_bootstrap.bind, Queue_producer.bind, Queue_worker.claim_one, Queue_worker.perform and Queue_worker.settle see test/job_scaffold/registered_fixture.ml in the framework checkout."
    ]
  | "data" -> result [
      section "migration" "Preview make:migration:preview NAME --json, generate with make:migration, register in database/migrations/dune and app_migrations.ml. Never edit applied versions. Review config/ grants separately.";
      section "relations" "For account-private data use Schema.Owner_scoped.create ~belongs_to:[(field,parent)] table fields. Append action lists parent first. It generates id, owner_id, unique owner/id and same-owner link columns and constraints. Use ~optional for nullable links. For custom keys see Schema.Unique.make and Schema.Foreign_key.composite.";
      section "queries" "Use typed Query.table, column, param, equal and and_. Name multiple arguments with Query.Params.(build (n @: n @: last text)) @@ fun params owner_id note_id value -> ... . Bind (owner,(id,value)) in that order. See app/repositories/owner_notes.ml.";
      section "access" "A generated shared repository is not owner-scoped. Follow Account_service.Recipient.with_owner with a live grant and Postgres.Work.with_access inside the transaction. Bind the verified recipient on every read and write. Register modules in app/repositories/dune."
    ]
  | "web" -> result [
      section "authenticated" "Follow bootstrap/owner_notes_browser.ml. Account_page.routes protects reads and mutations. Add your routes to private_pages in bootstrap/main.ml for discovery and serving.";
      section "forms" "Check compact recipient_change forms with dsprout --check-recipient-form --json. For up to 8 fields of 256 bytes use Recipient_form.Extended.declare, Account_service.Input.declared_form and Account_page.form_post. Add --extended to preflight. Keep exact fields, origin and CSRF checks.";
      section "commands" "Review bootstrap/main.ml commands and write registrations for effect declarations. Inspect the compiled command list before running any effects. Verify grants and policy boundaries.";
      section "build" "Review Dune edits then run framework-policy pin-inputs from the app root. Build @all @runtest. Verify routes, jobs and commands with inspect --json and examples with verify --examples --json."
    ]
  | _ -> fail 2 "unknown_guide" "Choose account, queue, data or web."

let dispatch ~implicit name authenticated registration recovery frontend online_indexes templates feature_flags preview json check extended fields topic =
  let generating = Option.is_some name || authenticated || registration || recovery ||
    frontend || online_indexes || templates || feature_flags || preview in
  match topic with
  | Some topic ->
    let result =
      if generating || check || extended || fields <> [] then
        fail 2 "invalid_profile" "Use --guide TOPIC alone or with --json."
      else guide topic in
    `Ok (render ~json "guide" result)
  | None when check || extended || fields <> [] ->
    let result =
      if not check || generating then
        fail 2 "invalid_profile" "Use --check-recipient-form with optional --extended, --field and --json, without an application name."
      else form_declaration ~extended fields in
    `Ok (render ~json "check:recipient-form" result)
  | None -> match name with
    | None -> `Error (true, "missing application NAME")
    | Some name when implicit && Dsprout.reserved marker name ->
        `Ok (render ~json "dsprout" (fail 2 "command_position"
          "Put the command before its options. Use dsprout new NAME to create a project."))
    | Some name -> `Ok (run name authenticated registration recovery frontend online_indexes templates feature_flags preview json)

let generate program man args =
  let topic = Arg.(value & opt (some string) None & info ["guide"] ~docv:"TOPIC"
    ~doc:"Print a short offline integration guide for account, queue, data or web. Omit NAME.") in
  let check = Arg.(value & flag & info ["check-recipient-form"]
    ~doc:"Show authenticated URL-encoded recipient form limits offline, or check --field declarations. Omit NAME. No project is created.") in
  let extended = Arg.(value & flag & info ["extended"]
    ~doc:"Check explicit Recipient_form.Extended byte declarations with --check-recipient-form.") in
  let fields = Arg.(value & opt_all string [] & info ["field"] ~docv:"NAME:BYTES"
    ~doc:"Declare a field and its maximum decoded byte length. Repeat with --check-recipient-form. Never pass submitted values.") in
  let name = Arg.(value & pos 0 (some string) None & info [] ~docv:"NAME") in
  let authenticated = Arg.(value & flag & info ["authenticated"]
    ~doc:"Generate the optional local authenticated starter and owner-private notes.") in
  let registration = Arg.(value & flag & info ["registration"]
    ~doc:"Enable local verified enrollment and an explicit durable delivery worker. Requires --authenticated.") in
  let recovery = Arg.(value & flag & info ["recovery"]
    ~doc:"Enable local password reset and its explicit delivery worker. Requires --authenticated.") in
  let frontend = Arg.(value & flag & info ["frontend"]
    ~doc:"Generate the same-origin notes client. Requires --authenticated.") in
  let online_indexes = Arg.(value & flag & info ["online-indexes"]
    ~doc:"Add an explicit typed registry and guarded concurrent index commands.") in
  let templates = Arg.(value & flag & info ["templates"]
    ~doc:"Generate a compiled home template and its typed view model.") in
  let feature_flags = Arg.(value & flag & info ["feature-flags"]
    ~doc:"Add explicit offline discovery for a reviewed feature flag catalog.") in
  let preview = Arg.(value & flag & info ["preview"] ~doc:"Render the exact file plan without filesystem access.") in
  let json = Arg.(value & flag & info ["json"] ~doc:"Emit a schema-versioned JSON envelope.") in
  let argv = Array.of_list (program :: args) in
  let doc = if program = "dsprout" then "Create, build and run DuneSprout applications."
    else "Generate a fresh typed OCaml application." in
  let info = Cmd.info program ~man ~version:App_template.version ~doc in
  let command = Cmd.v info
    Term.(ret (const (dispatch ~implicit:(program = "dsprout")) $ name $ authenticated $ registration $ recovery $ frontend $ online_indexes $ templates $ feature_flags $ preview $ json $ check $ extended $ fields $ topic)) in
  (* A 16-byte invocation reference from the OS entropy source, drawn before
     evaluation. Without entropy (for example an unsupported EIO_BACKEND) the
     original fixed line is printed. *)
  let reference =
    try Eio_main.run (fun env ->
      let bytes = Cstruct.create 16 in
      Eio.Flow.read_exact (Eio.Stdenv.secure_random env) bytes;
      let hex = String.concat "" (List.init 16 (fun index -> Printf.sprintf "%02x" (Cstruct.get_uint8 bytes index))) in
      if String.for_all (fun c -> c = '0') hex then None else Some hex)
    with Failure _ | Eio.Exn.Io _ | Unix.Unix_error _ | End_of_file -> None in
  let fatal = match reference with
    | Some hex -> "internal_error: Command failed unexpectedly (reference " ^ hex ^ ")"
    | None -> "internal_error: Command failed unexpectedly" in
  try Cmd.eval' ~argv ~catch:false command with _ ->
    close_out_noerr stdout;
    (try prerr_endline fatal
     with Sys_error _ -> close_out_noerr stderr);
    Cmd.Exit.internal_error

let () =
  let error code message =
    render ~json:(Array.mem "--json" Sys.argv) "dsprout" (fail 2 code message) in
  let reference = function
    | "account" -> List.assoc "ACCOUNT.md" App_auth_sources.reviewed
    | topic ->
        match guide topic with
        | Ok (`Assoc fields) ->
            fields |> List.filter_map (function
              | "topic", _ -> None
              | name, `String text -> Some (name ^ "  " ^ text)
              | _ -> None) |> String.concat "\n"
        | _ -> assert false in
  let emit summary reference =
    let next = "Review build input changes before framework-policy pin-inputs. Run dsprout verify." in
    if Array.mem "--json" Sys.argv then
      render ~json:true "context" (Ok (`Assoc (summary @ ["reference", `String reference; "next", `String next])))
    else (
      print_endline (Yojson.Basic.to_string (`Assoc summary));
      print_endline reference;
      print_endline next; 0) in
  exit (Dsprout.dispatch ~marker ~generate ~error ~reference ~emit)
