let imports = {app|open Cmdliner
module Config = Framework_core.Configuration
module Db = Framework_db
module P = Db.Postgres
|app}

let notes_import = {app|module N = Notes_repository
|app}

let common = {app|module H = Framework_http.Http
module Bootstrap = Framework_http_bootstrap
module Lifecycle = Bootstrap.Lifecycle
module M = Framework_migrate.Migrator
module Migration = Framework_migrate.Migration
let ( let* ) = Result.bind
let str s = `String s

type failure = {status:int; code:string; message:string}
let fail status code message = Error {status;code;message}
(* The last envelope error code: an audited write records it as its failed
   outcome code. *)
let last_failure = ref None
let emit ~json name result =
  let fields, code = match result with
    | Ok data -> ["ok",`Bool true; "data",data],0
    | Error e ->
        last_failure := Some e.code;
        ["ok",`Bool false; "error",`Assoc ["code",str e.code;"message",str e.message]],e.status in
  if json then
    print_endline (Yojson.Basic.to_string (`Assoc (["schema_version",`Int 1;"operation",str name] @ fields)))
  else (match result with
    | Ok data -> print_endline (Yojson.Basic.pretty_to_string data)
    | Error e -> prerr_endline e.message);
  code

let manifest = App_migrations.manifest
let binding make ~name setting = setting, make ~name ~setting
|app}

let notes_binding = {app|let runtime = binding Db.Connection_binding.runtime ~name:"notes" "FRAMEWORK_DATABASE_URL"
|app}

let configuration = {app|let migration = binding Db.Connection_binding.migration ~name:"migrations" "FRAMEWORK_MIGRATION_DATABASE_URL"

let config_error error =
  let code = match error with Config.Missing _ -> "missing_configuration" | _ -> "invalid_configuration" in
  {status=2;code;message=Config.message error}

let environment () =
  Result.map_error (fun error ->
    {status=2;code="invalid_environment";message=Config.message error})
    (Config.environment ~read:Sys.getenv_opt ())

let read_setting environment (name, binding) =
  let decode value = Result.map_error (fun _ -> ())
    (Db.Connection_binding.resolve ~read:(fun _ -> Some value) binding) in
  Result.map Config.values
    (Result.map_error config_error
      (Config.load ~environment ~read:Sys.getenv_opt (Config.required ~name ~decode)))

let guard environment ~writes ~force =
  if environment = Config.Production && writes && not force then
    fail 3 "production_guard" "Production database writes require --force and operator authorization."
  else Ok ()

let migration_result result = Result.map_error (fun error ->
  {status=4; code=M.code error; message=M.message error}) result

let with_env f =
  try Eio_main.run (fun env -> f (env :> Caqti_eio.stdenv)) with
  | Eio.Io _ -> fail 5 "operation_failed" "Local operation failed."

|app}

let notes_commands = {app|let database = function
  | Ok value -> Ok value
  | Error Db.Error.Conflict -> fail 4 "write_conflict" "The database rejected the write because its target or state conflicted."
  | Error Db.Error.Commit_unknown ->
      fail 4 "commit_unknown" "Inspect current database state before issuing another write."
  | Error _ -> fail 4 "database_error" "Database operation failed."

let note (row:N.note) = `Assoc ["id",str (Int64.to_string row.id); "body",str row.body]
let valid_body body = Result.map_error (fun _ ->
  {status=2; code="invalid_input"; message="A note must contain 1 through 256 UTF-8 bytes."}) (N.input body)
let valid_id key = Result.map_error (fun _ ->
  {status=2; code="invalid_id"; message="Use a positive canonical decimal note ID."}) (N.parse_id key)

let repository name ~writes ~force json prepare =
  emit ~json name (let* environment = environment () in
    let* () = guard environment ~writes ~force in
    let* run = prepare () in
    let* config = read_setting environment runtime in
    with_env (fun stdenv -> database (P.with_pool ~stdenv config run)))

let add body force json =
  repository "notes:add" ~writes:true ~force json (fun () ->
    let* input = valid_body body in
    Ok (fun pool -> Result.map note (N.add pool input)))

let list json =
  repository "notes:list" ~writes:false ~force:false json (fun () ->
    Ok (fun pool -> Result.map (fun rows -> `List (List.map note rows)) (N.list pool)))

let find key json =
  repository "notes:find" ~writes:false ~force:false json (fun () ->
    let* id = valid_id key in
    Ok (fun pool -> Result.map (Option.fold ~none:`Null ~some:note) (N.find pool id)))

let changed () = `Assoc ["changed", `Bool true]
let update key body force json =
  repository "notes:update" ~writes:true ~force json (fun () ->
    let* id = valid_id key in
    let* input = valid_body body in
    Ok (fun pool -> Result.map changed (N.update pool id input)))

let delete key force json =
  repository "notes:delete" ~writes:true ~force json (fun () ->
    let* id = valid_id key in
    Ok (fun pool -> Result.map changed (N.delete pool id)))

|app}

let migrations = {app|module Scaffold = Framework_migrate.Scaffold

let migration_source name version =
  Result.map_error (fun () -> {status=2; code="invalid_migration_name";
    message="Use a lowercase identifier and a 14-digit version"}) (Scaffold.plan ~name ~version)

let scaffold_fields plan =
  ["path", `String (Scaffold.path plan); "version", `String (Scaffold.version plan);
   "next_actions", `List (List.map (fun text -> `String text) Scaffold.next_actions)]

let preview_migration name version json =
  let result =
    let* plan = migration_source name version in
    Ok (`Assoc (scaffold_fields plan @ ["source", `String (Scaffold.source plan)])) in
  emit ~json "make:migration:preview" result

let make_migration name version json =
  let result = try Eio_main.run (fun env ->
    let version = match version with Some value -> value | None ->
      Scaffold.version_at (Eio.Time.now (Eio.Stdenv.clock env)) in
    let* plan = migration_source name version in
    match Scaffold.write ~cwd:(Eio.Stdenv.cwd env) plan with
    | Ok () -> Ok (`Assoc (scaffold_fields plan))
    | Error () -> fail 5 "operation_failed" "Could not create the migration source.")
  with Eio.Io _ ->
    fail 5 "operation_failed" "Could not create the migration source." in
  emit ~json "make:migration" result

let migration_identity ~version ~name ~checksum = ["version",str version;"name",str name;"checksum",str checksum]
let compiled_entry entry = `Assoc (migration_identity ~version:(Migration.version entry)
    ~name:(Migration.name entry) ~checksum:(Migration.checksum entry) @
    ["reversible",`Bool (Option.is_some (Migration.down entry))])
let application = `Assoc ["name",str Project_identity.name;"version",str Project_identity.version]

type doc_topic = Conventions | Workflow | Examples

let docs version topic json =
  let result = match version with
    | Some version when version <> Project_identity.version ->
        fail 2 "docs_version_unavailable" "Documentation is available for the linked application version"
    | _ ->
        let source id = str (List.assoc id Project_docs.reviewed) in
        let section id title = `Assoc ["id",str id;"title",str title;"text",source id] in
        let sections = match topic with
          | Some Examples -> []
          | Some Conventions -> [section "conventions" "Application conventions"]
          | Some Workflow -> [section "workflow" "Application workflow"]
          | None -> [section "conventions" "Application conventions";section "workflow" "Application workflow"] in
        let example id = `Assoc ["id",str id;"language",str "ocaml";"source",source id] in
        let examples = match topic with
          | Some Conventions | Some Workflow -> []
          | None | Some Examples -> List.map example ["public_route";"typed_migration"] in
        Ok (`Assoc ["application",application;"sections",`List sections;"examples",`List examples]) in
  emit ~json "docs" result

let migrate rollback steps version checksum individual pretend force json =
  emit ~json (if rollback then "migrate:rollback" else "migrate") (let* environment = environment () in
    let* operation = if rollback then
      match M.select_rollback ?steps ?version ?checksum manifest with
      | Ok operation -> Ok operation
      | Error issue -> let code,message = M.selection_diagnostic issue in fail 2 code message
      else match M.select_apply ?version:version ?checksum manifest with
      | Ok operation -> Ok operation
      | Error issue -> let code,message = Migration.verification_diagnostic issue in fail 2 code message in
    let* () = guard environment ~writes:(not pretend) ~force in
    let* config = read_setting environment migration in
    with_env (fun stdenv ->
      let result = if pretend then M.pretend ~stdenv config manifest operation
        else M.execute_with_batches ~individual ~stdenv config manifest operation in
      let* steps = migration_result result in
      Ok (`List (List.map (fun (step:M.step) ->
        `Assoc (migration_identity ~version:step.version ~name:step.name ~checksum:step.checksum @
          ["direction",str (match step.direction with Up -> "up" | Down -> "down");"sql",`List (List.map str step.sql)])) steps))))

let snapshots json =
  emit ~json "migrate:snapshots" (Ok (Snapshot_report.catalog manifest App_migrations.snapshots))

let bootstrap_snapshot name expected_checksum pretend force json =
  let module S = Framework_migrate.Snapshot in
  emit ~json "migrate:bootstrap" (let* environment = environment () in
    let* () = guard environment ~writes:(not pretend) ~force in
    let* snapshot = match S.find App_migrations.snapshots ~name with
      | Some snapshot -> Ok snapshot
      | None -> fail 2 "unknown_snapshot" "Unknown compiled snapshot" in
    let* () = match expected_checksum with
      | Some checksum when checksum <> S.checksum snapshot ->
          fail 4 "snapshot_identity_changed" "The compiled snapshot differs from the expected checksum"
      | _ -> Ok () in
    let* config = read_setting environment migration in
    with_env (fun stdenv ->
      let apply = if pretend then M.preview_bootstrap else M.bootstrap in
      let* () = migration_result (apply ~stdenv config manifest snapshot) in
      Ok (Snapshot_report.bootstrap ~pretend snapshot)))

let status pending json =
  Migration_status.report ~pending ~emit:(emit ~json "migrate:status")
    (let* environment = environment () in
     let* config = read_setting environment migration in
     with_env (fun stdenv -> migration_result (M.status ~stdenv config manifest)))

let css = "static/app.css"
let port_setting = "FRAMEWORK_PORT"
let assets_setting = "FRAMEWORK_ASSET_ROOT"
let listener_schema =
  let port value =
    match int_of_string_opt value with
    | Some p when p >= 0 && p <= 65535 &&
        String.for_all (function '0'..'9' -> true | _ -> false) value -> Ok p
    | _ -> Error () in
  let assets value = if value <> "" && String.length value <= 4096 then Ok value else Error () in
  Config.pair (Config.default ~name:port_setting ~decode:port "8080")
    (Config.default ~name:assets_setting ~decode:assets "public")

let listener_settings port root =
  let* environment = environment () in
  if environment = Config.Production then fail 3 "production_guard" "Production listener disabled."
  else
    let overrides = List.filter_map Fun.id [
      Option.map (fun port -> port_setting,string_of_int port) port;
      Option.map (fun root -> assets_setting,root) root
    ] in
    Result.map Config.values
      (Result.map_error config_error (Config.load ~environment ~overrides ~read:Sys.getenv_opt listener_schema))

let listener_domains count =
  Bootstrap.Domains.of_int count |> Result.map_error (fun _ ->
    {status=2;code="invalid_configuration";message="Invalid HTTP domain count."})

let on_listening port = Printf.printf "LISTENING 127.0.0.1:%d\n%!" port

let page_provider () = Lifecycle.resource ~name:"page-request"
  ~acquire:(fun ~sw:_ -> Ok (fun () -> Project_identity.name)) ~release:ignore

|app}

let public_routes = {app|let static_assets = [css]

let routes ?assets extra =
  let provider = page_provider () in
  let bind endpoint = Lifecycle.route endpoint ~provider in
  Web_routes.make ?assets ~bind extra

|app}

let public_server = {app|let serve port root count =
  let settings =
    let* port,root = listener_settings port root in
    let* domains = listener_domains count in
    Ok (port,root,domains) in
  match settings with
  | Error issue -> prerr_endline issue.message; issue.status
  | Ok (port,root,domains) ->
      try Eio_main.run (fun env ->
        match Bootstrap.validate ~clock:(Eio.Stdenv.mono_clock env) ~port () with
        | Error Bootstrap.Production_listener_disabled -> prerr_endline "Production listener disabled."; 3
        | Error _ -> prerr_endline "Invalid listener configuration."; 2
        | Ok listener ->
            let root = Eio.Path.(Eio.Stdenv.fs env / root) in
            let assets = Lifecycle.resource ~name:"static-assets"
              ~acquire:(fun ~sw:_ ->
                Result.map_error (fun _ -> ()) (Bootstrap.Assets.load_static ~root static_assets))
              ~release:ignore in
            match Lifecycle.run assets (fun assets ->
              let entry = Framework_view.Asset_manifest.entrypoint (Bootstrap.Assets.manifest assets) ~name:css in
              match entry with
              | Error _ -> prerr_endline "The stylesheet is missing from the declared assets."; 2
              | Ok entry ->
                  let registry () = routes ~assets:entry (Bootstrap.Assets.routes assets) in
                  Eio.Switch.run (fun sw ->
                    if Bootstrap.Domains.count domains = 1 then
                      match registry () with
                      | Error () -> prerr_endline "Invalid route registry."; 2
                      | Ok registry ->
                          (match Bootstrap.run_validated ~sw ~net:(Eio.Stdenv.net env)
                             ~trace_random:(Eio.Stdenv.secure_random env) ~on_listening listener registry with
                           | Ok () -> 0 | Error _ -> prerr_endline "Listener unavailable."; 5)
                    else
                      let with_worker _ serve = match registry () with
                        | Ok registry -> serve ?log_sink:None registry
                        | Error () -> raise (Bootstrap.Worker_refused Bootstrap.Worker_startup_failed) in
                      match Bootstrap.run_workers_validated ~sw ~env ~domains ~on_listening listener ~with_worker with
                      | Ok () -> 0 | Error _ -> prerr_endline "Listener unavailable."; 5)) with
            | Ok status -> status
            | Error _ -> prerr_endline "The reviewed static asset provider could not start."; 2)
      with Eio.Io _ -> prerr_endline "Listener unavailable."; 5

|app}

let catalog = {app|let catalog_identifier name =
  try Ok (Db.Identifier.make name) with Invalid_argument _ ->
    fail 2 "invalid_table" "Use a single lowercase table identifier."

let inspect_catalog operation json query =
  emit ~json operation (let* read = query in
    let* environment = environment () in
    let* config = read_setting environment catalog_binding in
    with_env (fun stdenv ->
      Result.map_error (fun e -> {status=4;code=Db.Error.code e;message=Db.Error.message e})
        (P.with_connection ~stdenv config read)))

let list_tables after json =
  inspect_catalog "db:show" json (let* after = match after with
    | None -> Ok None | Some s -> Result.map Option.some (catalog_identifier s) in
    Ok (Catalog_report.tables ?after))

let describe_table name json =
  inspect_catalog "db:table" json (Result.map Catalog_report.columns (catalog_identifier name))

let list_columns name after json =
  inspect_catalog "db:columns" json (let* table = catalog_identifier name in
    let* after = match after with
      | None -> Ok None
      | Some value -> (match P.Catalog.Column_cursor.of_string value with
        | Some cursor -> Ok (Some cursor)
        | None -> fail 2 "invalid_column_cursor" "Invalid column name cursor.") in
    Ok (Catalog_report.column_page table ?after))

let list_indexes name after json =
  inspect_catalog "db:indexes" json (let* table = catalog_identifier name in
    let* after = match after with
      | None -> Ok None
      | Some value -> (match P.Catalog.Index_cursor.of_string value with
        | Some cursor -> Ok (Some cursor)
        | None -> fail 2 "invalid_index_cursor" "Invalid index name cursor.") in
    Ok (Catalog_report.index_page table ?after))

let has_index table index json =
  inspect_catalog "db:has-index" json (let* table = catalog_identifier table in
    let* index =
      try Ok (Db.Identifier.make index) with Invalid_argument _ ->
        fail 2 "invalid_index" "Use a single lowercase index identifier." in
    Ok (Catalog_report.presence table index))

|app}

(* The generated selector type lists only the selectors the starter's own
   writes use. *)
let selector_type ~forced ~migration ~local =
  "[ " ^ String.concat " | " ((if forced then ["`Forced"] else []) @ (if migration then ["`Migration"] else []) @
                              ["`Migration_previewed"] @ (if local then ["`Local of string"] else [])) ^ " ]"

let commands_header ~single_domain ~forced ~migration ~local = {app|let inspect_routes () =
  let* assets = Bootstrap.Assets.static_routes_for_inspect static_assets |> Result.map_error (fun _ -> ()) in
  routes assets

let check_examples () =
  let home (entry:H.manifest_entry) = match entry with
    | {name="home.index";meth=Get;access=Public _;csrf=Safe_method;_} -> true
    | _ -> false in
  match inspect_routes () with
  | Ok registry when List.exists home (H.routes registry) &&
                     Framework_migrate.Snapshot.matches App_migrations.initial_snapshot manifest ->
      Ok [str "public_route";str "typed_migration"]
  | _ -> fail 2 "example_verification_failed" "A compiled documentation example failed"

let verify version checksum examples json =
  let result = match Migration.verify manifest ~version ~checksum with
    | Error reason -> let code,message = Migration.verification_diagnostic reason in fail 2 code message
    | Ok entry ->
        let* checked = if examples then check_examples () else Ok [] in
        Ok (`Assoc ["application",application;"examples",`List checked;
                    "migration",Option.fold ~none:`Null ~some:compiled_entry entry]) in
  emit ~json "verify" result

let job_scaffold preview name version chain_step batch_job routed_chain_step routed_batch_job queue allow_queues json =
  let operation = if preview then "make:job:preview" else "make:job" in
  let result =
    match Queue_scaffold.plan_with_routed_modes ~chain_step ~batch_job ~routed_chain_step ~routed_batch_job ~queue ~allow_queues ~name ~version with
    | Error message -> fail 2 "invalid_job_declaration" message
    | Ok plan ->
        let fields = Queue_scaffold.fields plan in
        if preview then Ok (`Assoc (fields @ ["source", str (Queue_scaffold.source plan)]))
        else
          match Eio_main.run (fun env -> Queue_scaffold.write ~cwd:(Eio.Stdenv.cwd env) plan) with
          | Ok () -> Ok (`Assoc fields)
          | Error () -> fail 5 "operation_failed" "Could not create the job declaration source" in
  emit ~json operation result

let package_scaffold preview name json =
  let operation = if preview then "make:package:preview" else "make:package" in
  let result =
    match Package_scaffold.plan ~name with
    | Error () -> fail 2 "invalid_package_name" "Use 1–40 lowercase ASCII letters, digits and single hyphens, starting with a letter."
    | Ok reviewed ->
        let open Package_scaffold in
        let data = ["name", `String (Package_scaffold.name reviewed); "package", `String (package reviewed);
          "module", `String (module_name reviewed); "version", `String (version reviewed);
          "destination", `String (package reviewed)] in
        if preview then
          let files = List.map (fun (path,content) -> `Assoc ["path", `String path; "content", `String content])
            (files reviewed) in
          Ok (`Assoc (data @ ["files", `List files]))
        else match publish reviewed with
          | Ok () -> Ok (`Assoc (data @ ["complete", `Bool true]))
          | Error Unsafe_parent -> fail 2 "unsafe_parent" "Run inside a directory you own that other users cannot write."
          | Error Exists -> fail 3 "destination_exists" "Destination exists. Inspect it or choose a fresh name."
          | Error Unavailable -> fail 5 "workspace_unavailable" "The destination could not be reserved."
          | Error Interrupted ->
              fail 5 "publication_interrupted" "Publication could not be confirmed. Inspect the retained package and completion marker before choosing a fresh name." in
  emit ~json operation result

let policy_scaffold preview name json =
  let operation = if preview then "make:policy:preview" else "make:policy" in
  let result =
    match Policy_scaffold.plan ~name with
    | Error () -> fail 2 "invalid_policy_declaration" "Use a lowercase policy identifier"
    | Ok plan ->
        let fields = ["name",`String (Policy_scaffold.name plan); "path",`String (Policy_scaffold.path plan);
          "next_actions",`List (List.map (fun text -> `String text) Policy_scaffold.next_actions)] in
        if preview then Ok (`Assoc (fields @ ["source",`String (Policy_scaffold.source plan)]))
        else match Eio_main.run (fun env -> Policy_scaffold.write ~cwd:(Eio.Stdenv.cwd env) plan) with
          | Ok () -> Ok (`Assoc fields)
          | Error () -> fail 5 "operation_failed" "Could not create the policy source" in
  emit ~json operation result

let resource_scaffold preview name resource_type fields json =
  let operation = if preview then "make:resource:preview" else "make:resource" in
  let result =
    match Resource_scaffold.plan ~name ~resource_type ~fields with
    | Error () -> fail 2 "invalid_resource_declaration" "Use a valid resource name, type and distinct field names"
    | Ok reviewed ->
        let open Resource_scaffold in
        let data = ["name", `String (Resource_scaffold.name reviewed); "type", `String (type_name reviewed);
          "path", `String (path reviewed); "fields", `List (List.map (fun field -> `String field) (field_names reviewed));
          "next_actions", `List (List.map (fun text -> `String text) next_actions)] in
        if preview then Ok (`Assoc (data @ ["source", `String (source reviewed)]))
        else match Eio_main.run (fun env -> write ~cwd:(Eio.Stdenv.cwd env) reviewed) with
          | Ok () -> Ok (`Assoc data)
          | Error () -> fail 5 "operation_failed" "Could not create the resource source" in
  emit ~json operation result

let repository_scaffold preview name table text_column json =
  let operation = if preview then "make:repository:preview" else "make:repository" in
  let result =
    match Repository_scaffold.plan ~name ~table ~text_column with
    | Error () -> fail 2 "invalid_repository_declaration"
        "Use a lowercase repository name, a table identifier and a text column other than id"
    | Ok reviewed ->
        let open Repository_scaffold in
        let fields = ["name",`String (Repository_scaffold.name reviewed); "table",`String (Repository_scaffold.table reviewed);
          "text_column",`String (Repository_scaffold.text_column reviewed); "path",`String (path reviewed);
          "next_actions",`List (List.map (fun text -> `String text) next_actions)] in
        if preview then Ok (`Assoc (fields @ ["source",`String (source reviewed)]))
        else match Eio_main.run (fun env -> write ~cwd:(Eio.Stdenv.cwd env) reviewed) with
          | Ok () -> Ok (`Assoc fields)
          | Error () -> fail 5 "operation_failed" "Could not create the repository source" in
  emit ~json operation result

(* Every database read and write runs through [read] or [write]: its body is
   a thunk that runs after parsing, behind the registry's checks (spec
   Decision 10 of agent-dev-03) and the operator audit gate
   (Framework_audit_command). An invalid FRAMEWORK_ENV is refused with
   invalid_environment first, and a --grant in development or test with
   grant_invalid. In production every database invocation that may proceed
   needs a verified operator grant for this exact invocation (grant_required,
   grant_invalid, grant_mismatch, grant_expired, grant_unavailable or
   grant_exhausted otherwise, with no effect), consumed with its signed
   audit intent; the outcome follows the body. In development and test a
   write that may proceed appends a signed intent entry first and refuses
   with audit_unavailable and no effect when it cannot. *)
let json = Arg.(value & flag & info ["json"] ~doc:"Emit a schema-versioned JSON envelope.")
module Audit = Framework_audit_command
let audit_unavailable ~json name (refusal : Audit.refusal) = emit ~json name (match refusal with
  | Audit_unavailable -> fail 4 "audit_unavailable" "Operator audit unavailable; the command was not run"
  | Grant_unavailable -> fail 4 "grant_unavailable" "Operator grants unavailable; the command was not run"
  | Grant_mismatch -> fail 3 "grant_mismatch" "The audit installation does not admit this invocation")
let audit_result = Result.map_error (fun ({status; code; message} : Audit.failure) -> {status; code; message})
let audit_failure ({status; code; message} : failure) : Audit.failure = {status; code; message}

(* [command] is private: only [command] (never gated), [listener], [read]
   and [write] (always gated) and the fixed audit store entries construct
   it, so ordinary code cannot mark a command as gated. Startup refuses any
   command that is not gated unless its effect is offline_read or
   workspace_write: a database command or a listener registered with
   [command] stops the whole registry. The declared effect kind is reviewed
   source: a write declared as a read is not detected. *)
module Registry : sig
  (* [production] and [preview] are the production admission this
     constructor declares for the command and its --pretend variant (spec
     Decision 4), projected by capabilities --json. *)
  type command = private {name:string; effect_kind:string; json:bool; pretend:bool; gated:bool;
                          production:Audit.admission; preview:Audit.admission option; run:int Cmd.t}
  val command : string -> string -> string -> json:bool -> int Term.t -> command
  (* A listener. Its body is a thunk that runs only in development or test:
     in production (an unset FRAMEWORK_ENV is production) the registry prints
     "Production listener disabled." and exits 3, and under an invalid
     FRAMEWORK_ENV it prints the environment error and exits 2, before the
     body runs. It takes the registry's --grant, which is refused in
     development and test and never admits a listener in production. *)
  val listener : ?json:bool -> string -> string -> (unit -> int) Term.t -> command
  (* A database_read command. Its body is a thunk that runs only after
     Cmdliner has parsed the invocation and the registry has admitted it; in
     production it needs a read grant. Cmdliner evaluates the term that
     builds the thunk while it parses, so building it must have no effect
     (reviewed source, not a type guarantee): a staged term that runs the
     read and returns a constant thunk runs it before the gate. *)
  val read : string -> string -> json:bool -> (unit -> int) Term.t -> command
  (* Whether this parsed invocation writes, whether it may write a
     production database and the class of the grant it needs there are
     decided inside the registry from the plain selector, its own --force,
     --pretend and --grant terms and FRAMEWORK_ENV. The body receives the
     same parsed force and pretend and must honour them (reviewed source).
     No scope value exists for other code to build, pre-evaluate or pass.
     A production mutation without --force runs the body unaudited, whose
     guard refuses it with production_guard; its grant is not read.|app} ^ (if forced then {app|
     `Forced: a mutation needing --force and a write grant in production.|app} else "") ^ (if migration then {app|
     `Migration: a migration needing --force and a migration grant in
     production.|app} else "") ^ {app|
     `Migration_previewed: a migration unless --pretend, which is a preview
     needing a read grant in production; the migration needs --force and a
     migration grant.|app} ^ (if local then {app|
     `Local refusal: a local-only mutation with no flag; in production the
     registry prints [refusal] on stderr and exits 2 before the body runs,
     with or without a grant, unaudited.|app} else "") ^ {app| *)
  type selector = |app} ^ selector_type ~forced ~migration ~local ^ {app|
  val write : string -> string -> string -> json:bool -> scope:selector ->
    (force:bool -> pretend:bool -> int) Term.t -> command
  (* audit:install and audit:upgrade, the two writes that never pass the
     audit gate: one creates the store and appends its own signed
     installation entry at position 1, the other upgrades a store that
     predates operator grants (or re-applies the writer grants of a current
     one) and appends its own signed upgrade entry. Each checks its own
     operator grant. audit:verify checks its own read grant and appends
     nothing. *)
  val audit_install : command
  val audit_upgrade : command
  val audit_verify : command
end = struct
  type command = {name:string; effect_kind:string; json:bool; pretend:bool; gated:bool;
                  production:Audit.admission; preview:Audit.admission option; run:int Cmd.t}
  (* Startup refuses an ungated command whose effect is not an offline read
     or a workspace write, so only those run here, with no grant. *)
  let command name doc effect_kind ~json term =
    let production = match effect_kind with
      | "offline_read" | "workspace_write" -> Audit.Admitted
      | _ -> Audit.Refused in
    {name; effect_kind; json; pretend=false; gated=false; production; preview=None;
     run=Cmd.v (Cmd.info name ~doc) term}
  (* A read grant, never with --force; an audited read appends its intent
     and outcome. *)
  let read_class = Framework_grant.Read
  let read_grant ~audited =
    Audit.Granted {grant_class=read_class; force=false; audited; unattended=false}
  let production_grant grant_class =
    Audit.Granted {grant_class; force=true; audited=true; unattended=false}
  let application = Project_identity.name, Project_identity.version
  (* The registry's own --grant. Its value is a path the gate reads; the
     file never grants anything by its location. *)
  let grant = Arg.(value & opt (some string) None & info ["grant"] ~docv:"FILE"
    ~doc:"Operator grant file for this exact production invocation (framework.grant.v1). Refused in development and test.")
  let outside_production ~json name = emit ~json name (fail 3 "grant_invalid" "Grants apply only in production")
  (* A production database invocation: the grant is verified for this
     application, operation, class and the argv Cmdliner matched after the
     command name, then consumed with the audit intent. The class comes only
     from the compiled registration. *)
  let granted ~json name grant_class grant body =
    Audit.granted ~application ~operation:name ~grant_class ~grant ~arguments:(Audit.invocation_arguments name)
      ~last_failure ~fail:(fun ({status; code; message} : Audit.failure) -> emit ~json name (Error {status; code; message}))
      body
  let listener ?(json=false) name doc term =
    let run body grant = match environment () with
      | Error issue -> prerr_endline issue.message; issue.status
      | Ok Config.Production -> prerr_endline "Production listener disabled."; 3
      | Ok (Config.Development | Config.Test) when Option.is_some grant ->
          prerr_endline "grant_invalid: Grants apply only in production"; 3
      | Ok (Config.Development | Config.Test) -> body () in
    {name; effect_kind="listener"; json; pretend=false; gated=true; production=Audit.Refused; preview=None;
     run=Cmd.v (Cmd.info name ~doc) Term.(const run $ term $ grant)}
  let read name doc ~json:json_output term =
    let json = if json_output then json else Term.const false in
    let run json grant body = match environment () with
      | Error refused -> emit ~json name (Error refused)
      | Ok (Config.Development | Config.Test) when Option.is_some grant -> outside_production ~json name
      | Ok (Config.Development | Config.Test) ->
          Audit.gate_read ~operation:name ~refuse:(audit_unavailable ~json name) body
      | Ok Config.Production -> granted ~json name read_class grant body in
    {name; effect_kind="database_read"; json=json_output; pretend=false; gated=true;
     production=read_grant ~audited:true; preview=None;
     run=Cmd.v (Cmd.info name ~doc) Term.(const run $ json $ grant $ term)}
  type selector = |app} ^ selector_type ~forced ~migration ~local ^ {app|
  let force = Arg.(value & flag & info ["force"] ~doc:"Permit a separately authorized production write. This flag grants no operator authority.")
  let pretend = Arg.(value & flag & info ["pretend"] ~doc:"Check live history without applying changes.")
  type scope = Mutation of {production:bool; grant_class:Framework_grant.grant_class} | Preview|app} ^
  (if local then " | Local of string" else "") ^ {app|
  (* The class of each mutation selector. The capability row ([admits])
     and the gate ([parsed], then [granted]) both take it from here, so they
     cannot differ. *)
  let mutation_class = function
|app} ^ (if forced then {app|    | `Forced -> Framework_grant.Write
|app} else "") ^ (if migration then {app|    | `Migration -> Framework_grant.Migration
|app} else "") ^ {app|    | `Migration_previewed -> Framework_grant.Migration
  (* The scope and the body's force and pretend come from the same parsed
     terms of this command. A --pretend preview is a read-class invocation. *)
|app} ^ (if forced || migration then {app|  let mutation grant_class = Term.(const (fun force ->
      Mutation {production=force; grant_class}, force, false) $ force)
|app} else "") ^ {app|  let parsed : selector -> _ = function
|app} ^ (if forced then {app|    | `Forced -> mutation (mutation_class `Forced)
|app} else "") ^ (if migration then {app|    | `Migration -> mutation (mutation_class `Migration)
|app} else "") ^ {app|    | `Migration_previewed -> Term.(const (fun pretend force ->
          (if pretend then Preview
           else Mutation {production=force; grant_class=mutation_class `Migration_previewed}),
          force, pretend) $ pretend $ force)
|app} ^ (if local then {app|    | `Local refusal -> Term.(const (fun () -> Local refusal, false, false) $ const ())
|app} else "") ^ {app|  let previews : selector -> bool = function
|app} ^ (if forced then {app|    | `Forced -> false
|app} else "") ^ (if migration then {app|    | `Migration -> false
|app} else "") ^ {app|    | `Migration_previewed -> true
|app} ^ (if local then {app|    | `Local _ -> false
|app} else "") ^ {app|  let admits : selector -> Audit.admission = function
|app} ^ (if forced then {app|    | `Forced -> production_grant (mutation_class `Forced)
|app} else "") ^ (if migration then {app|    | `Migration -> production_grant (mutation_class `Migration)
|app} else "") ^ {app|    | `Migration_previewed -> production_grant (mutation_class `Migration_previewed)
|app} ^ (if local then {app|    | `Local _ -> Audit.Refused
|app} else "") ^ {app|  let write name doc effect_kind ~json:json_output ~scope term =
    let gate ~json ~production body =
      Audit.gate ~application ~operation:name ~last_failure
        ~refuse:(audit_unavailable ~json name) (Audit.scope ~mutation:true ~production) body in
    let run json (scope, force, pretend) grant body =
      let body () = body ~force ~pretend in
      match environment (), scope with
      | Error refused, (Mutation _ | Preview|app} ^ (if local then " | Local _" else "") ^ {app|) -> emit ~json name (Error refused)
      | Ok (Config.Development | Config.Test), (Mutation _ | Preview|app} ^ (if local then " | Local _" else "") ^ {app|)
        when Option.is_some grant -> outside_production ~json name
      | Ok (Config.Development | Config.Test), Mutation {production; grant_class=_} -> gate ~json ~production body
      | Ok (Config.Development | Config.Test), Preview ->
          Audit.gate_read ~operation:name ~refuse:(audit_unavailable ~json name) body
|app} ^ (if local then {app|      | Ok (Config.Development | Config.Test), Local _ -> gate ~json ~production:false body
      | Ok Config.Production, Local refusal -> prerr_endline refusal; 2
|app} else "") ^ {app|      | Ok Config.Production, Mutation {production=false; grant_class=_} -> gate ~json ~production:false body
      | Ok Config.Production, Mutation {production=true; grant_class} -> granted ~json name grant_class grant body
      | Ok Config.Production, Preview -> granted ~json name read_class grant body in
    let json = if json_output then json else Term.const false in
    {name; effect_kind; json=json_output; pretend=previews scope; gated=true; production=admits scope;
     preview=(if previews scope then Some (read_grant ~audited:true) else None);
     run=Cmd.v (Cmd.info name ~doc) Term.(const run $ json $ parsed scope $ grant $ term)}
  let store = Audit.store App_audit_store.manifest ~pins:App_audit_store.pins
  let store_command name run force grant json =
    emit ~json name (audit_result (run store
      ~guard:(fun () -> Result.map_error audit_failure
        (let* environment = environment () in guard environment ~writes:true ~force))
      ~migration:(fun () -> Result.map_error audit_failure
        (let* environment = environment () in read_setting environment migration))
      ~application ~grant))
  let store_entry name doc production run =
    {name; effect_kind="database_write"; json=true; pretend=false; gated=true; production; preview=None;
     run=Cmd.v (Cmd.info name ~doc) Term.(const (store_command name run) $ force $ grant $ json)}
  let audit_install = store_entry "audit:install"
    "Install the pinned operator audit store; requires --force and a bootstrap grant in production."
    Audit.Bootstrap Audit.install
  let audit_upgrade = store_entry "audit:upgrade"
    "Upgrade an audit store installed before operator grants, or re-apply its writer grants; requires --force and a migration grant in production."
    (production_grant Framework_grant.Migration) Audit.upgrade
  let audit_verify =
    let verify expect_head grant json =
      emit ~json "audit:verify" (audit_result (Audit.verify_granted ~application ~grant ~expect_head ())) in
    (* It checks a read grant but appends nothing. *)
    {name="audit:verify"; effect_kind="database_read"; json=true; pretend=false; gated=true;
     production=read_grant ~audited:false; preview=None;
     run=Cmd.v (Cmd.info "audit:verify"
       ~doc:"Verify the signed operator audit chain with the reader login. In production a store with an installation needs a read grant bound to it, which is neither consumed nor recorded.")
       Term.(const verify
         $ Arg.(value & opt (some string) None & info ["expect-head"] ~docv:"POSITION"
             ~doc:"Require at least this operator-retained head position; a lower head is reported as truncated.")
         $ grant $ json)}
end
include Registry

let chain_step = Arg.(value & flag & info ["chain-step"] ~doc:"Generate a member or callback job for ordered chains.")
let batch_job = Arg.(value & flag & info ["batch-job"] ~doc:"Generate a job for batch members or callbacks.")
let routed_chain_step = Arg.(value & flag & info ["routed-chain-step"]
  ~doc:"Generate a routed member or callback for an ordered chain. Requires --queue.")
let routed_batch_job = Arg.(value & flag & info ["routed-batch-job"]
  ~doc:"Generate a routed member or callback for an independent batch. Requires --queue.")
let queue = Arg.(value & opt (some string) None & info ["queue"] ~docv:"NAME"
  ~doc:"Default queue for a routed standalone job, chain member or batch member.")
let allow_queues = Arg.(value & opt_all string [] & info ["allow-queue"] ~docv:"NAME"
  ~doc:"Allow an additional destination for a routed job. Repeat for each destination.")
let port = Arg.(value & opt (some int) None & info ["port"] ~doc:"Override FRAMEWORK_PORT. Use 0 for a free port.")
let http_domains = Arg.(value & opt int 1 & info ["http-domains"] ~doc:"Number of HTTP serving domains (|app} ^ (if single_domain then "1 only" else "1 to 4") ^ {app|).")
let root = Arg.(value & opt (some string) None & info ["assets"] ~doc:"Override FRAMEWORK_ASSET_ROOT.")
let argument index label = Arg.(required & pos index (some string) None & info [] ~docv:label)

let audit_commands = [
  command "audit:key-init" "Exclusively create the private operator audit signing seed." "workspace_write" ~json:true
    Term.(const (fun json -> emit ~json "audit:key-init" (audit_result (Audit.key_init ()))) $ json);
  audit_verify;
  audit_install;
  audit_upgrade;
]

|app}

let public_commands = {app|let commands = [
  listener "serve" "Serve the local development application."
    Term.(const (fun port root domains () -> serve port root domains) $ port $ root $ http_domains);
  write "notes:add" "Insert a bound note." "database_write" ~json:true ~scope:`Forced
    Term.(const (fun body json ~force ~pretend:_ -> add body force json) $ argument 0 "BODY" $ json);
  read "notes:list" "List up to 50 notes." ~json:true Term.(const (fun json () -> list json) $ json);
  read "notes:find" "Look up one note by ID." ~json:true
    Term.(const (fun key json () -> find key json) $ argument 0 "ID" $ json);
  write "notes:update" "Replace the body of one note by ID." "database_write" ~json:true ~scope:`Forced
    Term.(const (fun key body json ~force ~pretend:_ -> update key body force json) $ argument 0 "ID" $ argument 1 "BODY" $ json);
  write "notes:delete" "Delete one note by ID." "database_write" ~json:true ~scope:`Forced
    Term.(const (fun key json ~force ~pretend:_ -> delete key force json) $ argument 0 "ID" $ json);
|app}

let command_report ~online_indexes = {app|  read "db:show" "List public tables visible to the notes runtime login." ~json:true
    Term.(const (fun after json () -> list_tables after json)
      $ Arg.(value & opt (some string) None & info ["after"] ~docv:"TABLE") $ json);
  read "db:columns" "Page through selectable columns of a public table." ~json:true
    Term.(const (fun table after json () -> list_columns table after json)
      $ argument 0 "TABLE" $ Arg.(value & opt (some string) None & info ["after"] ~docv:"COLUMN") $ json);
  read "db:indexes" "Page through visible indexes of a public table." ~json:true
    Term.(const (fun table after json () -> list_indexes table after json)
      $ argument 0 "TABLE" $ Arg.(value & opt (some string) None & info ["after"] ~docv:"INDEX") $ json);
  read "db:table" "Inspect selectable public table columns through the notes runtime login." ~json:true
    Term.(const (fun table json () -> describe_table table json) $ argument 0 "TABLE" $ json);
  read "db:has-index" "Check for a usable public table index visible to the notes runtime login." ~json:true
    Term.(const (fun table index json () -> has_index table index json) $ argument 0 "TABLE" $ argument 1 "INDEX" $ json);
  command "make:package:preview" "Render a pure extension package source tree offline." "offline_read" ~json:true
    Term.(const (package_scaffold true) $ argument 0 "NAME" $ json);
  command "make:package" "Exclusively create a pure extension package source tree." "workspace_write" ~json:true
    Term.(const (package_scaffold false) $ argument 0 "NAME" $ json);
  command "make:policy:preview" "Render a typed owner policy offline." "offline_read" ~json:true
    Term.(const (policy_scaffold true) $ argument 0 "NAME" $ json);
  command "make:policy" "Exclusively create a typed owner policy source file." "workspace_write" ~json:true
    Term.(const (policy_scaffold false) $ argument 0 "NAME" $ json);
  command "make:resource:preview" "Render typed JSON:API projection source offline." "offline_read" ~json:true
    Term.(const (resource_scaffold true) $ argument 0 "NAME"
      $ Arg.(required & opt (some string) None & info ["type"] ~docv:"TYPE")
      $ Arg.(value & opt_all string [] & info ["field"] ~docv:"FIELD") $ json);
  command "make:resource" "Exclusively create typed JSON:API projection source." "workspace_write" ~json:true
    Term.(const (resource_scaffold false) $ argument 0 "NAME"
      $ Arg.(required & opt (some string) None & info ["type"] ~docv:"TYPE")
      $ Arg.(value & opt_all string [] & info ["field"] ~docv:"FIELD") $ json);
  command "make:repository:preview" "Render editable typed repository source offline." "offline_read" ~json:true
    Term.(const (repository_scaffold true) $ argument 0 "NAME"
      $ Arg.(required & opt (some string) None & info ["table"] ~docv:"TABLE")
      $ Arg.(value & opt string "body" & info ["text-column"] ~docv:"COLUMN") $ json);
  command "make:repository" "Exclusively create a reviewed repository source file." "workspace_write" ~json:true
    Term.(const (repository_scaffold false) $ argument 0 "NAME"
      $ Arg.(required & opt (some string) None & info ["table"] ~docv:"TABLE")
      $ Arg.(value & opt string "body" & info ["text-column"] ~docv:"COLUMN") $ json);
  command "make:job:preview" "Render editable typed job source offline." "offline_read" ~json:true
    Term.(const (job_scaffold true) $ argument 0 "NAME"
      $ Arg.(required & opt (some string) None & info ["job-version"] ~docv:"VERSION")
      $ chain_step $ batch_job $ routed_chain_step $ routed_batch_job $ queue $ allow_queues $ json);
  command "make:job" "Exclusively create editable typed job source under app/jobs." "workspace_write" ~json:true
    Term.(const (job_scaffold false) $ argument 0 "NAME"
      $ Arg.(required & opt (some string) None & info ["job-version"] ~docv:"VERSION")
      $ chain_step $ batch_job $ routed_chain_step $ routed_batch_job $ queue $ allow_queues $ json);
  command "docs" "Read the application guidance and examples compiled into this executable." "offline_read" ~json:true
    Term.(const docs
      $ Arg.(value & opt (some string) None & info ["app-version"] ~docv:"VERSION")
      $ Arg.(value & opt (some (enum ["conventions",Conventions;"workflow",Workflow;"examples",Examples])) None
          & info ["topic"] ~docv:"TOPIC") $ json);
  command "make:migration:preview" "Preview editable migration source." "offline_read" ~json:true
    Term.(const preview_migration $ argument 0 "NAME"
      $ Arg.(required & opt (some string) None & info ["migration-version"] ~docv:"VERSION") $ json);
  command "make:migration" "Exclusively create editable migration source." "workspace_write" ~json:true
    Term.(const make_migration $ argument 0 "NAME"
      $ Arg.(value & opt (some string) None & info ["migration-version"] ~docv:"VERSION") $ json);
  command "migrate:snapshots" "List reviewed snapshot identities and cutoffs offline." "offline_read" ~json:true
    Term.(const snapshots $ json);
  write "migrate:bootstrap" "Initialize an exclusively provisioned empty database from a reviewed snapshot." "database_write" ~json:true
    ~scope:`Migration_previewed Term.(const (fun name checksum json ~force ~pretend -> bootstrap_snapshot name checksum pretend force json)
      $ argument 0 "SNAPSHOT"
      $ Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256") $ json);
  write "migrate" "Apply registered migrations." "database_write" ~json:true ~scope:`Migration_previewed
    Term.(const (fun version checksum individual json ~force ~pretend -> migrate false None version checksum individual pretend force json)
      $ Arg.(value & opt (some string) None & info ["expect-version"] ~docv:"VERSION"
          ~doc:"Apply exactly this migration if it is the next pending version.")
      $ Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256"
          ~doc:"Require the reviewed checksum for the selected version.")
      $ Arg.(value & flag & info ["step"] ~doc:"Record each pending migration in its own batch.") $ json);
  write "migrate:rollback" "Roll back a reviewed migration or the latest batch." "database_write" ~json:true
    ~scope:`Migration_previewed Term.(const (fun steps version checksum individual json ~force ~pretend ->
        migrate true steps version checksum individual pretend force json)
      $ Arg.(value & opt (some int) None & info ["step"] ~docv:"N" ~doc:"Roll back N applied migrations.")
      $ Arg.(value & opt (some string) None & info ["expect-version"] ~docv:"VERSION" ~doc:"Require the latest applied version to match.")
      $ Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256" ~doc:"Pin the compiled checksum of that version.")
      $ Term.const false $ json);
  command "verify" "Verify the linked application and optional compiled migration pin." "offline_read" ~json:true
    Term.(const verify
      $ Arg.(value & opt (some string) None & info ["expect-migration-version"] ~docv:"VERSION"
          ~doc:"Look up a 14-digit version in the compiled manifest.")
      $ Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256"
          ~doc:"Compare the selected migration with this reviewed lowercase SHA-256 checksum.")
      $ Arg.(value & flag & info ["examples"] ~doc:"Check the compiled home route and pinned initial migration.") $ json);
  read "migrate:status" "Read compiled migration status." ~json:true
    Term.(const (fun pending json () -> status pending json) $ Migration_status.pending $ json);
] @ audit_commands

|app} ^ (if online_indexes then "let commands = commands @ online_commands\n\n" else "") ^ {app|let command_entry ~name ~effect_kind ~json ~pretend =
  `Assoc ["name",str name; "effect",str effect_kind; "json_output",`Bool json;
    "variants", `List (if pretend then [`Assoc ["flag",str "--pretend"; "effect",str "database_read"]] else [])]

let inspection jobs chains =
  match inspect_routes () with
  | Error () -> fail 2 "invalid_route_registry" "Invalid route registry"
  | Ok registry ->
        let entries = H.routes registry in
        let version = Route_report.starter_version ~baseline:|app}

let command_end ~feature_flags = {app| entries in
        |app} ^ (if feature_flags then {app|let* version,flag_fields = match App_flags.catalog with
          | None -> Ok (version,[])
          | Some (Error _) -> fail 2 "invalid_flag_catalog" "Invalid feature flag catalog"
          | Some (Ok flags) -> Ok (Flag_discovery.inspect ~baseline:version flags) in
        |app} else "") ^ {app|match Queue_discovery.inspect_contract ~baseline:version ~chains jobs with
        | Error () -> fail 2 "invalid_chain_catalog" "Invalid chain catalog"
        | Ok (version,jobs,chain_fields) -> Ok (version,entries,jobs,chain_fields|app} ^
          (if feature_flags then " @ flag_fields" else "") ^ {app|)

let inspect jobs chains commands json =
  let result =
    let* version,entries,jobs,fields = inspection jobs chains in
    let commands = List.map (fun c -> c.name, command_entry ~name:c.name ~effect_kind:c.effect_kind
      ~json:c.json ~pretend:c.pretend) commands in
    let commands = ("inspect",command_entry ~name:"inspect" ~effect_kind:"offline_read" ~json:true ~pretend:false)
      :: commands |> List.sort (fun (a,_) (b,_) -> String.compare a b) in
    Ok (`Assoc (["manifest_version",`Int version;"application",application;
         "routes",`List (List.map Route_report.route_entry entries);
         "migrations",`List (List.map compiled_entry (Migration.entries manifest));
         "commands",`List (List.map snd commands);"jobs",`List jobs;"events",`List []] @ fields)) in
  emit ~json "inspect" result

(* capabilities --json (spec Decision 14): the production admission each
   registry constructor declared, from the compiled registry alone. *)
let capabilities commands json =
  let rows = List.map (fun c ->
      Audit.capability ~name:c.name ~effect_kind:c.effect_kind ~production:c.production ~pretend:c.preview)
    commands in
  emit ~json "capabilities"
    (match Audit.capabilities ~application:(Project_identity.name, Project_identity.version) rows with
     | Ok data -> Ok data
     | Error () -> fail 2 "invalid_command_registry" "Invalid command registry")

let schema_term jobs chains =
  let version = function
    | Schema_selection.Inspect ->
        (match inspection jobs chains with Ok (version,_,_,_) -> Some version | Error _ -> None)
    | Schema_selection.Routes -> None in
  let registered name =
    name = "schema" || name = "inspect" || name = "capabilities" ||
    List.exists (fun c -> c.name = name && c.json) commands in
  let resolve contract operation json =
    match Schema_selection.select ~contract ~operation with
    | Error reason -> `Error (true,reason)
    | Ok selection ->
        let result = match Schema_selection.lookup ~documents:Cli_schemas.documents ~registered ~version selection with
          | Some data -> Ok data
          | None -> fail 2 "unknown_contract" "Unknown output schema" in
        `Ok (emit ~json "schema" result) in
  Term.(ret (const resolve $ Arg.(value & pos 0 (some string) None & info [] ~docv:"CONTRACT")
    $ Schema_selection.operation $ json))

let () =
  match App_jobs.registry with
  | Error _ -> prerr_endline "invalid_job_registry: Invalid job registry"; exit 2
  | Ok jobs ->
      match Chain_catalog.load jobs with
      | Error _ -> prerr_endline "invalid_chain_catalog: Invalid chain catalog"; exit 2
      | Ok chains ->
          let schema = command "schema" "List or read the output schemas compiled into this application."
            "offline_read" ~json:true (schema_term jobs chains) in
          (* Filled below with every registered command, before evaluation. *)
          let registered = ref [] in
          let capability = command "capabilities"
            "List each command's production admission and grant class offline." "offline_read" ~json:true
            Term.(const (fun json -> capabilities !registered json) $ json) in
          let commands = capability :: schema :: commands in
          let describe = command "inspect" "Inspect compiled application declarations offline."
            "offline_read" ~json:true Term.(const (inspect jobs chains commands) $ json) in
          registered := describe :: commands;
          (* A database command registered outside [read] or [write] would run
             its effect while Cmdliner parses, before any gate, and a listener
             outside [listener] would skip the registry's production refusal:
             refuse the whole registry (the shared rule of
             Framework_audit_command, with listeners reserved to [listener]). *)
          if List.exists (fun c -> not (c.gated ||
              (c.effect_kind <> "listener" && Audit.ungated_effect_permitted c.effect_kind))) commands
          then (prerr_endline "invalid_command_registry: Ungated database command"; exit 2);
          (* Cosmetic help prefix only. Audit and discovery always use the linked identity. *)
          let name = if Sys.argv.(0) = "dsprout" then "dsprout" else Project_identity.name in
          let command = Cmd.group (Cmd.info name ~version:Project_identity.version)
            (List.map (fun c -> c.run) (describe::commands)) in
          (* The fatal boundary prints the fixed internal_error line with the
             invocation reference, the trace of this invocation's audit
             entries. *)
          (* Option and command names match only in full, whatever
             CMDLINER_LEGACY_PREFIXES says: an abbreviation of --grant or
             --force is a usage error, never an argument the grant binds. *)
          exit (Audit.eval (fun () -> Cmd.eval' ~catch:false ~env:Audit.command_environment command))
|app}

let online_index_commands = {app|module Online_cli = Online_index_commands.Make (struct
  type nonrec failure = failure
  let plans = Online_index_plans.plans
  let error status code message = {status; code; message}
  let connection ~force ~mutation =
    let* environment = environment () in
    let* () = guard environment ~writes:mutation ~force in
    let name = "FRAMEWORK_MIGRATION_DATABASE_URL" in
    let decode uri = Result.map_error (fun _ -> ())
      (P.Config.migration ~statement_timeout_ms:20000 ~lock_timeout_ms:5000 ~uri ()) in
    Result.map Config.values
      (Result.map_error config_error
        (Config.load ~environment ~read:Sys.getenv_opt (Config.required ~name ~decode)))
  let emit = emit
end)

let online_commands = List.map (fun (entry : Online_index_commands.command) ->
  (* The online write bodies take the registry's parsed --force and
     --pretend; the registry builds the scope from the same terms. The read
     is a thunk behind the registry's read gate. *)
  match entry.kind with
  | Offline term -> command entry.name entry.doc "offline_read" ~json:true Term.(const (fun run -> run ()) $ term)
  | Read term -> read entry.name entry.doc ~json:true term
  | Write term -> write entry.name entry.doc "database_write" ~json:true ~scope:`Migration term
  | Write_with_preview term -> write entry.name entry.doc "database_write" ~json:true ~scope:`Migration_previewed term)
  (Online_cli.commands ~json)

|app}

let command_tail ~online_indexes ~feature_flags = command_report ~online_indexes ^ "7" ^ command_end ~feature_flags

let main ~online_indexes ~feature_flags = imports ^ notes_import ^ common ^ notes_binding ^ configuration ^
  "let catalog_binding = runtime\n" ^ catalog ^ notes_commands ^ migrations ^ public_routes ^ public_server ^ commands_header ~single_domain:false ~forced:true ~migration:online_indexes ~local:false ^
  (if online_indexes then online_index_commands else "") ^ public_commands ^ command_tail ~online_indexes ~feature_flags
