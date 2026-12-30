module M = Framework_migrate.Migrator

let manifest = Framework_migrate.Migration.manifest [
  Demo_data.M20261203000001_create_notes.migration;
  Demo_data.M20261204010000_create_account_login.migration;
]

let step_json (step : M.step) =
  `Assoc ["version", `String step.version; "sql", `List (List.map (fun sql -> `String sql) step.sql)]

let () =
  let run = match Sys.argv with
    | [|_; "migrate"; "--json"|] -> M.up
    | [|_; "migrate:rollback"; "--pretend"; "--json"|] ->
        fun ~stdenv config manifest -> M.pretend ~stdenv config manifest (Rollback (Some 1))
    | [|_; "migrate:rollback"; "--json"|] -> M.rollback ~steps:1
    | _ -> exit 2 in
  match Sys.getenv_opt "FRAMEWORK_ENV", Sys.getenv_opt "FRAMEWORK_TEST_MIGRATION_URI" with
  | Some "test", Some uri ->
      (match Framework_db.Postgres.Config.migration ~uri () with
       | Error _ -> exit 2
       | Ok config ->
           Eio_main.run (fun env ->
             match run ~stdenv:(env :> Caqti_eio.stdenv) config manifest with
             | Error error -> prerr_endline (M.message error); exit 4
             | Ok steps ->
                 let data = `List (List.map step_json steps) in
                 print_endline (Yojson.Safe.to_string (`Assoc ["data", data]))))
  | _ -> exit 2
