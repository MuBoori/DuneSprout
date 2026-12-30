open Framework_db
module P = Postgres
module Online = Framework_migrate.Migrator.Online

let target = Query.table "online_records"
let column = Option.value ~default:"value" (Sys.getenv_opt "FRAMEWORK_TEST_INDEX_COLUMN")
let value = Query.column target column Sql_type.int64
let plan =
  let name = Option.value ~default:"online_records_value" (Sys.getenv_opt "FRAMEWORK_TEST_INDEX_NAME") in
  let unique = Sys.getenv_opt "FRAMEWORK_TEST_INDEX_UNIQUE" = Some "1" in
  Online.plan (Schema.Index.make ~name ~unique (Query.asc value) [])

let () = Eio_main.run (fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = Result.get_ok (P.Config.migration ~statement_timeout_ms:20000 ~lock_timeout_ms:5000
    ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let result = match Sys.argv.(1) with
    | "apply" -> Online.apply ~stdenv config plan
    | "status" -> Online.status ~stdenv config plan
    | "adopt" -> Online.adopt ~stdenv config plan ~attempt:Sys.argv.(2) ~oid:(Int64.of_string Sys.argv.(3))
    | "clear" -> Online.clear_absent ~stdenv config plan ~attempt:Sys.argv.(2)
    | _ -> invalid_arg "unknown fixture command" in
  match result with
  | Ok report -> Printf.printf "%s %Ld %s\n" (Online.state_name report.state) (Option.value ~default:0L report.oid) (Option.value ~default:"-" report.attempt)
  | Error error -> Printf.printf "%s\n" (Online.error_code error); exit 4)
