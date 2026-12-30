open Framework_db
open Framework_migrate
module P = Postgres
module M = Migrator

let table = Query.table "rolling_records"
let text = Sql_type.text ~max_bytes:32 ()
let optional_label = Query.column table "label" (Sql_type.option text)
let label = Query.column table "label" text

let initial = Migration.create ~version:"20261206000001" ~name:"create_rolling_records"
  ~up:[Schema.create_table table [Schema.id "id"; Schema.column "body" text]]
  ~down:(Some [Schema.drop_table table])
let expand = Migration.create ~version:"20261206000002" ~name:"add_optional_label"
  ~up:[Schema.add_column table (Schema.column "label" (Sql_type.option text))]
  ~down:(Some [Schema.drop_column optional_label])
let contract = Migration.create ~version:"20261206000003" ~name:"require_label"
  ~up:[Schema.set_not_null optional_label ~to_:label]
  ~down:(Some [Schema.drop_not_null label ~to_:optional_label])
let history = Migration.manifest [initial; expand; contract]

let report success = function
  | Ok data -> success data
  | Error (M.Database Error.Timeout) -> print_endline "busy"; exit 4
  | Error (M.Database _) -> print_endline "database"; exit 4
  | Error error -> failwith (M.message error)

let () =
  if Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" then invalid_arg "owned fixture only";
  Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  let config = Result.get_ok (P.Config.migration ~lock_timeout_ms:350
    ~uri:(Sys.getenv "FRAMEWORK_TEST_MIGRATION_URI") ()) in
  let apply history = M.up ~stdenv config history |> report (fun changes ->
    Printf.printf "applied %d\n" (List.length changes)) in
  match Sys.argv.(1) with
  | "initial" -> apply (Migration.manifest [initial])
  | "expand" -> apply (Migration.manifest [initial; expand])
  | "contract" -> apply history
  | "status" ->
      M.status ~stdenv config history |> report (fun rows ->
        let state (row : M.status) = match row.state with Applied _ -> "applied" | Pending -> "pending" in
        print_endline (String.concat " " (List.map state rows)))
  | "rollback" ->
      M.rollback ~steps:1 ~stdenv config history |> report (fun changes ->
        Printf.printf "rolled-back %d\n" (List.length changes))
  | "backfill" ->
      let parameter = Sql_type.option text in
      let update = Query.update table ~params:(Sql_type.scalar parameter)
        [Query.set optional_label (Query.param parameter)] ~where:(Query.is_null optional_label) in
      let count = Result.get_ok (P.with_connection ~stdenv config (fun session ->
        P.transaction session (fun () -> P.exec session update (Some "backfilled")))) in
      Printf.printf "backfilled %d\n" count
  | _ -> invalid_arg "invalid migration command"
