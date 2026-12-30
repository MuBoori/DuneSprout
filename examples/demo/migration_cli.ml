open Cmdliner
module P = Framework_db.Postgres
module M = Framework_migrate.Migrator
module N = Demo_data.Notes_repository
open Cli_output
let ( let* ) = Result.bind
let json_string s = `String s
let database_error e =
  {exit_code=4; code=Framework_db.Error.code e; message=Framework_db.Error.message e}
let db result = Result.map_error database_error result
let migration_error e = {exit_code=4; code=M.code e; message=M.message e}
let required name = match Sys.getenv_opt name with
  | Some value when value <> "" -> Ok value
  | _ -> fail 2 "missing_configuration" (name ^ " is required")
let guard ~force ~mutation =
  match Sys.getenv_opt "FRAMEWORK_ENV" with
  | Some ("development" | "test") -> Ok ()
  | Some "production" | None -> if mutation && not force then
      fail 3 "production_guard" "Production changes require --force; an unset FRAMEWORK_ENV is treated as production"
      else Ok ()
  | Some _ -> fail 2 "invalid_environment" "FRAMEWORK_ENV must be development, test, or production"
let config () =
  let* uri = required "FRAMEWORK_MIGRATION_DATABASE_URL" in
  Result.map_error (fun _ -> {exit_code = 2; code = "invalid_configuration"; message = "Invalid migration database configuration"})
    (P.Config.local_migration ~uri ())
let evaluate f =
  try Eio_main.run f with
    | Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ -> fail 5 "operation_failed" "Operation failed; no confidential diagnostics are emitted"
let run ~json operation f = emit ~json operation (evaluate f)
let step_json (step : M.step) = `Assoc ["version", `String step.version; "name", `String step.name;
  "checksum", `String step.checksum; "direction", `String (match step.direction with Up -> "up" | Down -> "down");
  "sql", `List (List.map json_string step.sql)]
let migrate rollback steps expected checksum individual pretend force json () = run ~json (if rollback then "migrate:rollback" else "migrate") (fun env ->
  let manifest = Demo_data.App_migrations.manifest in
  let* operation = if rollback then
    match M.select_rollback ?steps ?version:expected ?checksum manifest with
    | Ok operation -> Ok operation
    | Error issue -> let code,message = M.selection_diagnostic issue in fail 2 code message
    else match M.select_apply ?version:expected ?checksum manifest with
      | Ok operation -> Ok operation
      | Error issue -> let code,message = Framework_migrate.Migration.verification_diagnostic issue in fail 2 code message in
  let* () = guard ~force ~mutation:(not pretend) in
  let* config = config () in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let result = if pretend then M.pretend ~stdenv config manifest operation
    else M.execute_with_batches ~individual ~stdenv config manifest operation in
  Result.map (fun steps -> `List (List.map step_json steps)) (Result.map_error migration_error result))
module Snapshot = Framework_migrate.Snapshot

let list_snapshots json =
  emit ~json "migrate:snapshots" (Ok (Snapshot_report.catalog Demo_data.App_migrations.manifest
    Demo_data.App_migrations.snapshots))

let bootstrap name expected_checksum pretend force json () = run ~json "migrate:bootstrap" (fun env ->
  let* () = guard ~force ~mutation:(not pretend) in
  let* snapshot = match Snapshot.find Demo_data.App_migrations.snapshots ~name with
    | Some compiled -> Ok compiled
    | None -> fail 2 "unknown_snapshot" "Unknown compiled snapshot" in
  let* () = match expected_checksum with
    | Some expected when expected <> Snapshot.checksum snapshot ->
        fail 4 "snapshot_identity_changed" "The compiled snapshot differs from the expected checksum"
    | _ -> Ok () in
  let* config = config () in
  let perform = if pretend then M.preview_bootstrap else M.bootstrap in
  let* () = Result.map_error migration_error (perform ~stdenv:(env :> Caqti_eio.stdenv) config
      Demo_data.App_migrations.manifest snapshot) in
  Ok (Snapshot_report.bootstrap ~pretend snapshot))

let status pending json () =
  Migration_status.report ~pending ~emit:(emit ~json "migrate:status") (evaluate (fun env ->
    let* config = config () in
    Result.map_error migration_error
      (M.status ~stdenv:(env :> Caqti_eio.stdenv) config Demo_data.App_migrations.manifest)))
module Scaffold = Framework_migrate.Scaffold

let migration_source name version =
  Result.map_error (fun () -> {exit_code=2; code="invalid_migration_name";
    message="Use a lowercase identifier and a 14-digit version"}) (Scaffold.plan ~name ~version)

let scaffold_fields plan =
  ["path", `String (Scaffold.path plan); "version", `String (Scaffold.version plan);
   "next_actions", `List (List.map (fun text -> `String text) Scaffold.next_actions)]

let preview_migration name version json =
  let result =
    let* plan = migration_source name version in
    Ok (`Assoc (scaffold_fields plan @ ["source", `String (Scaffold.source plan)])) in
  emit ~json "make:migration:preview" result

let make_migration name version json = run ~json "make:migration" (fun env ->
  let version = match version with Some value -> value | None ->
    Scaffold.version_at (Eio.Time.now (Eio.Stdenv.clock env)) in
  let* plan = migration_source name version in
  match Scaffold.write ~cwd:(Eio.Stdenv.cwd env) plan with
  | Ok () -> Ok (`Assoc (scaffold_fields plan))
  | Error () -> fail 5 "operation_failed" "Operation failed; no confidential diagnostics are emitted")
let note_json note = `Assoc ["id", `String (N.id_string (N.id note)); "body", `String (N.body note)]
let id value = Result.map_error (fun message -> {exit_code = 2; code = "invalid_id"; message}) (N.parse_id value)
let input decode value = Result.map_error (fun _ -> {exit_code = 2; code = "invalid_input"; message = "Body must contain 1..4096 bytes and no NUL"}) (decode ["body", value])
let runtime_config () =
  let* uri = required "FRAMEWORK_DATABASE_URL" in
  Result.map_error (fun _ -> {exit_code = 2; code = "invalid_configuration"; message = "Invalid runtime database configuration"}) (P.Config.runtime ~uri ())

let table_identifier name =
  try Ok (Framework_db.Identifier.make name) with Invalid_argument _ ->
    fail 2 "invalid_table" "Use a single lowercase table identifier"

let list_tables after json () = run ~json "db:show" (fun env ->
  let* after = match after with None -> Ok None | Some s -> Result.map Option.some (table_identifier s) in
  let* () = guard ~force:false ~mutation:false in
  let* config = runtime_config () in
  db (P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) config (Catalog_report.tables ?after)))

let describe_table name json () = run ~json "db:table" (fun env ->
  let* table = table_identifier name in
  let* () = guard ~force:false ~mutation:false in
  let* config = runtime_config () in
  db (P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) config (Catalog_report.columns table)))

let list_columns name after json () = run ~json "db:columns" (fun env ->
  let* table = table_identifier name in
  let* after = match after with
    | None -> Ok None
    | Some value -> (match P.Catalog.Column_cursor.of_string value with
      | Some cursor -> Ok (Some cursor)
      | None -> fail 2 "invalid_column_cursor" "Invalid column name cursor") in
  let* () = guard ~force:false ~mutation:false in
  let* config = runtime_config () in
  db (P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) config (Catalog_report.column_page table ?after)))

let list_indexes name after json () = run ~json "db:indexes" (fun env ->
  let* table = table_identifier name in
  let* after = match after with
    | None -> Ok None
    | Some value -> (match P.Catalog.Index_cursor.of_string value with
      | Some cursor -> Ok (Some cursor)
      | None -> fail 2 "invalid_index_cursor" "Invalid index name cursor") in
  let* () = guard ~force:false ~mutation:false in
  let* config = runtime_config () in
  db (P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) config (Catalog_report.index_page table ?after)))

let has_index table index json () =
  let operation = "db:has-index" in
  let read =
    let* table = table_identifier table in
    let* index =
      try Ok (Framework_db.Identifier.make index) with Invalid_argument _ ->
        fail 2 "invalid_index" "Use a single lowercase index identifier" in
    Ok (Catalog_report.presence table index) in
  match read with
  | Error error -> emit ~json operation (Error error)
  | Ok read -> run ~json operation (fun env ->
      let* () = guard ~force:false ~mutation:false in
      let* config = runtime_config () in
      db (P.with_connection ~stdenv:(env :> Caqti_eio.stdenv) config read))

let notes operation identifier body force json () = run ~json operation (fun env ->
  let* () = guard ~force ~mutation:(List.mem operation ["notes:create"; "notes:update"; "notes:delete"]) in
  let* config = runtime_config () in
  (* Separate outer connection errors from safe application validation errors. *)
  match P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config (fun pool ->
    let repo = N.of_pool pool in
    Ok (match operation with
    | "notes:create" -> let* value = input N.decode_create body in Result.map note_json (db (N.create repo value))
    | "notes:list" -> Result.map (fun rows -> `List (List.map note_json rows)) (db (N.list repo ()))
    | "notes:find" -> let* value = id identifier in Result.map (function None -> `Null | Some note -> note_json note) (db (N.find repo value))
    | "notes:update" -> let* key = id identifier in let* value = input N.decode_update body in
        Result.map (fun changed -> `Assoc ["changed", `Bool changed]) (db (N.update repo key value))
    | "notes:delete" -> let* key = id identifier in Result.map (fun changed -> `Assoc ["changed", `Bool changed]) (db (N.delete repo key))
    | _ -> fail 2 "unknown_operation" "Unknown repository operation")) with
  | Ok result -> result | Error error -> Error (database_error error))
let json = Arg.(value & flag & info ["json"] ~doc:"Emit a versioned JSON result for automation (after argument parsing).")
let force_doc = "Override the production environment guard. This flag does not grant operator authorization."
let force = Arg.(value & flag & info ["force"] ~doc:force_doc)
(* The write registry's own --force and --pretend: a write's body receives
   the values its audit scope was decided from. *)
let flags = Cli_command.flags ~force:force_doc ~pretend:"Validate live history and show SQL; do not apply DDL."

let command ~name ~doc ~effect_kind ~variant term =
  Cli_command.make ~name ~doc ~effect_kind ~json_output:true ~variant (Cli_command.lift term)

(* Database writes are thunks behind the audit gate. A dry run is a
   read-class invocation, not audited; a production mutation is audited only
   when --force lets it proceed. The registry decides that from its own flags
   and passes them to the body. *)
let write ~name ~doc ~scope term = Cli_command.make_write ~name ~doc ~flags ~json ~scope term

(* Database reads are thunks behind the same gate: nothing of a read's effect
   runs while Cmdliner parses it. *)
let read ~name ~doc term = Cli_command.make_read ~name ~doc ~json ~scope:Plain_read term

module Online = M.Online

let online_plans =
  let open Framework_db in
  let table = Query.table "notes" in
  let body = Query.column table "body" (Sql_type.text ~max_bytes:4096 ()) in
  let id = Query.column table "id" Sql_type.int64 in
  [Online.plan (Schema.Index.make ~name:"notes_online_body" (Query.asc body) [Query.asc id])]

let online_config () =
  let* uri = required "FRAMEWORK_MIGRATION_DATABASE_URL" in
  Result.map_error (fun _ -> {exit_code=2; code="invalid_configuration"; message="Invalid migration database configuration"})
    (P.Config.migration ~statement_timeout_ms:20000 ~lock_timeout_ms:5000 ~uri ())

module Online_cli = Online_index_commands.Make (struct
  type nonrec failure = failure
  let plans = online_plans
  let error exit_code code message = {exit_code; code; message}
  let connection ~force ~mutation =
    let* () = guard ~force ~mutation in
    online_config ()
  let emit = emit
end)

let online_commands = List.map (fun (entry : Online_index_commands.command) ->
  match entry.kind with
  | Offline term -> Cli_command.make ~name:entry.name ~doc:entry.doc ~effect_kind:Offline_read ~json_output:true
      ~variant:No_variant Term.(const (fun run _context -> run ()) $ term)
  | Read term -> read ~name:entry.name ~doc:entry.doc term
  | Write term -> write ~name:entry.name ~doc:entry.doc ~scope:Migration term
  | Write_with_preview term -> write ~name:entry.name ~doc:entry.doc ~scope:Migration_previewed term)
  (Online_cli.commands ~json)

let commands = online_commands @ [
  read ~name:"db:show" ~doc:"List selectable public tables using the runtime role."
    Term.(const list_tables $ Arg.(value & opt (some string) None & info ["after"] ~docv:"TABLE") $ json);
  read ~name:"db:columns" ~doc:"Page through selectable columns of a public table."
    Term.(const list_columns $ Arg.(required & pos 0 (some string) None & info [] ~docv:"TABLE") $ Arg.(value & opt (some string) None & info ["after"] ~docv:"COLUMN") $ json);
  read ~name:"db:indexes" ~doc:"Page through visible indexes of a public table."
    Term.(const list_indexes $ Arg.(required & pos 0 (some string) None & info [] ~docv:"TABLE") $ Arg.(value & opt (some string) None & info ["after"] ~docv:"INDEX") $ json);
  read ~name:"db:table" ~doc:"Inspect selectable columns of a public table using the runtime role."
    Term.(const describe_table $ Arg.(required & pos 0 (some string) None & info [] ~docv:"TABLE") $ json);
  read ~name:"db:has-index" ~doc:"Check for a usable public table index visible to the runtime role."
    Term.(const has_index $ Arg.(required & pos 0 (some string) None & info [] ~docv:"TABLE")
                         $ Arg.(required & pos 1 (some string) None & info [] ~docv:"INDEX") $ json);
  write ~name:"migrate" ~doc:"Apply pending compiled migrations atomically, one migration at a time."
    ~scope:Migration_previewed
    Term.(const (fun expected checksum individual json ~force ~pretend ->
        migrate false None expected checksum individual pretend force json ())
      $ Arg.(value & opt (some string) None & info ["expect-version"] ~docv:"VERSION"
          ~doc:"Apply exactly this migration if it is the next pending version.")
      $ Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256"
          ~doc:"Require the reviewed checksum for the selected version.")
      $ Arg.(value & flag & info ["step"] ~doc:"Record each pending migration in its own batch.") $ json);
  command ~name:"migrate:snapshots" ~doc:"List compiled snapshot identities and migration cutoffs offline."
    ~effect_kind:Offline_read ~variant:No_variant Term.(const list_snapshots $ json);
  write ~name:"migrate:bootstrap" ~doc:"Apply a registered snapshot to an exclusively provisioned empty target."
    ~scope:Migration_previewed
    Term.(const (fun name checksum json ~force ~pretend -> bootstrap name checksum pretend force json ())
      $ Arg.(required & pos 0 (some string) None & info [] ~docv:"SNAPSHOT") $
      Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256"
        ~doc:"Require the compiled snapshot to match the reviewed SHA-256 identity.") $ json);
  read ~name:"migrate:status" ~doc:"Inspect checksums, batches and pending migrations."
    Term.(const status $ Migration_status.pending $ json);
  write ~name:"migrate:rollback" ~doc:"Roll back the latest batch, after complete preflight."
    ~scope:Migration_previewed
    Term.(const (fun steps expected checksum individual json ~force ~pretend ->
        migrate true steps expected checksum individual pretend force json ())
      $ Arg.(value & opt (some int) None & info ["step"] ~doc:"Rollback the latest N migrations instead of the latest batch.") $
      Arg.(value & opt (some string) None & info ["expect-version"] ~docv:"VERSION"
        ~doc:"Roll back only this compiled migration if it is still the latest applied version. After commit_unknown, inspect status before further action.") $
      Arg.(value & opt (some string) None & info ["expect-checksum"] ~docv:"SHA256"
        ~doc:"Pin the reviewed checksum of the expected version.") $ Term.const false $ json);
  command ~name:"make:migration:preview" ~doc:"Render the exact migration source for a chosen version offline."
    ~effect_kind:Offline_read ~variant:No_variant
    Term.(const preview_migration $ Arg.(required & pos 0 (some string) None & info [] ~docv:"NAME") $
      Arg.(required & opt (some string) None & info ["migration-version"] ~docv:"VERSION"
        ~doc:"Select the 14-digit migration version to preview.") $ json);
  command ~name:"make:migration" ~doc:"Exclusively create editable migration source under database/migrations."
    ~effect_kind:Workspace_write ~variant:No_variant
    Term.(const make_migration $ Arg.(required & pos 0 (some string) None & info [] ~docv:"NAME") $
      Arg.(value & opt (some string) None & info ["migration-version"] ~doc:"Explicit 14-digit version; defaults to UTC timestamp.") $ json);
] @ List.map (fun (operation, effect_kind, needs_id, needs_body) ->
  let identifier = if needs_id then Arg.(required & pos 0 (some string) None & info [] ~docv:"ID") else Term.const "" in
  let body = if needs_body then Arg.(required & pos (if needs_id then 1 else 0) (some string) None & info [] ~docv:"BODY") else Term.const "" in
  let doc = "Operate on the public notes demonstration repository (list returns at most 50 rows)." in
  match effect_kind with
  | `Database_write ->
      write ~name:operation ~doc ~scope:Forced
        Term.(const (fun identifier body json ~force ~pretend:_ -> notes operation identifier body force json ())
              $ identifier $ body $ json)
  (* The notes reads keep the --force flag they have always accepted. *)
  | `Database_read -> read ~name:operation ~doc Term.(const (notes operation) $ identifier $ body $ force $ json))
  [
    "notes:create", `Database_write, false, true;
    "notes:list", `Database_read, false, false;
    "notes:find", `Database_read, true, false;
    "notes:update", `Database_write, true, true;
    "notes:delete", `Database_write, true, false;
  ]
