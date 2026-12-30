open Cmdliner
module P = Framework_db.Postgres
module E = Framework_db.Error
module M = Framework_migrate.Migrator
module D = Framework_migrate.Migration
module S = Framework_migrate.Seed
module L = Library_seed
let ( let* ) = Result.bind
let fail status code message = Error (status,code,message)
let database = function
  | E.Commit_unknown -> 4,"commit_unknown","The commit outcome is unknown"
  | error -> 4,"database_error",E.message error
let guard_error = function
  | S.Invalid_environment -> 2,"invalid_environment","Invalid FRAMEWORK_ENV"
  | S.Production_guard -> 3,"production_guard","Production writes require --force"
let authority force = Result.map_error guard_error (S.authorize ~force)
let seed_error = function
  | S.Guard error -> guard_error error
  | S.Mismatch -> 4,"seed_conflict","A stored fixture conflicts with the requested data"
  | S.Database error -> database error
let config key make = match Sys.getenv_opt key with
  | Some uri when uri <> "" -> Result.map_error (fun _ -> 2,"invalid_configuration","Invalid fixture database configuration") (make ~uri ())
  | _ -> fail 2 "missing_configuration" (key ^ " is required")
let emit ~json operation result =
  let data,status = match result with
    | Ok data -> ["ok",`Bool true;"data",data],0
    | Error (status,code,message) -> ["ok",`Bool false;"error",`Assoc ["code",`String code;"message",`String message]],status in
  let value = `Assoc (["schema_version",`Int 1;"operation",`String operation] @ data) in
  print_endline (if json then Yojson.Basic.to_string value else Yojson.Basic.pretty_to_string value);
  status
let command name doc term = Cmd.v (Cmd.info name ~doc) term
let json = Arg.(value & flag & info ["json"] ~doc:"Write one compact JSON v1 envelope.")
let force = Arg.(value & flag & info ["force"] ~doc:"Permit a production write after separate operator authorization.")
let migration m = `Assoc ["version",`String (D.version m);"name",`String (D.name m);"checksum",`String (D.checksum m)]
let inspect json =
  emit ~json "inspect" (Ok (`Assoc ["seeds",`List (List.map (fun s -> `String s) (S.names L.manifest));
    "migrations",`List (List.map migration (D.entries L.migrations));
    "maximum_rows",`Int Framework_migrate.Factory.maximum_rows;
    "session_advisory_locks",`Assoc ["migrate",`String "exclusive";"migrate --pretend",`String "exclusive"];
    "operations",`Assoc ["inspect",`String "offline";"preview",`String "offline";"seed",`String "database_write";
                         "migrate",`String "database_write";"migrate --pretend",`String "database_read"]]))
let execute ~json operation f =
  let result = try Eio_main.run f with Eio.Exn.Io _ | Unix.Unix_error _ | Failure _ ->
    fail 5 "operation_failed" "Fixture operation failed" in
  emit ~json operation result
let migrate pretend force json = execute ~json "migrate" (fun env ->
  let* _ = authority (pretend || force) in
  let* config = config "FRAMEWORK_FIXTURE_MIGRATION_DATABASE_URL" P.Config.local_migration in
  let stdenv = (env :> Caqti_eio.stdenv) in
  let result = if pretend then M.pretend ~stdenv config L.migrations Apply else M.up ~stdenv config L.migrations in
  Result.map (fun steps -> `List (List.map (fun (s : M.step) ->
    `Assoc ["version",`String s.version;"name",`String s.name;"checksum",`String s.checksum;
            "sql",`List (List.map (fun sql -> `String sql) s.sql)]) steps))
    (Result.map_error (function M.Database error -> database error | e -> 4,"migration_error",M.message e) result))
let prepare name input = match S.prepare L.manifest ~name input with
  | Ok prepared -> Ok prepared
  | Error S.Unknown_seed -> fail 2 "unknown_seed" "Unknown registered seed"
  | Error S.Invalid_input -> fail 2 "invalid_input" "Seed or row count outside bounds"
let preview name input json =
  emit ~json "preview" (Result.map (fun p -> `Assoc ["seed",`String name;"rows",`Int (S.rows p)]) (prepare name input))
let apply name input force json = execute ~json "seed" (fun env ->
  let* permission = authority force in
  let* prepared = prepare name input in
  let* config = config "FRAMEWORK_FIXTURE_DATABASE_URL" (P.Config.local_runtime ~user:"framework_fixture") in
  let* result = Result.map_error database (P.with_pool ~stdenv:(env :> Caqti_eio.stdenv) config
      (fun pool -> Ok (S.run permission ~pool prepared))) in
  let* report = Result.map_error seed_error result in
  Ok (`Assoc ["inserted",`Int report.inserted;"existing",`Int report.existing]))
let name = Arg.(required & pos 0 (some string) None & info [] ~docv:"NAME" ~doc:"Compiled seed name from inspect.")
let input =
  let seed = Arg.(value & opt int64 1L & info ["seed"] ~doc:"Deterministic integer seed, 0 through 2147483647.") in
  let parents = Arg.(value & opt int 2 & info ["parents"] ~doc:"Number of shelves in the library.") in
  let children = Arg.(value & opt int 2 & info ["children"] ~doc:"Books per shelf. The entire graph may contain up to 256 rows.") in
  let state = Arg.(value & opt (enum ["active",L.Active;"archived",L.Archived]) L.Active &
                   info ["state"] ~doc:"Shelf state.") in
  Term.(const (fun seed parents children state -> {L.seed;parents;children;state}) $ seed $ parents $ children $ state)
let () =
  let commands = [
    command "inspect" "List the compiled seed, migration manifest and operation effects." Term.(const inspect $ json);
    command "preview" "Prepare and count the deterministic graph offline." Term.(const preview $ name $ input $ json);
    command "migrate" "Apply or preview the isolated fixture migration." Term.(const migrate $
      Arg.(value & flag & info ["pretend"] ~doc:"Read pending steps without applying them.") $ force $ json);
    command "seed" "Verify or create the registered example graph atomically." Term.(const apply $ name $ input $ force $ json)
  ] in
  exit (Cmd.eval' (Cmd.group (Cmd.info "framework-fixture" ~doc:"Operate the opt-in library fixture database.") commands))
