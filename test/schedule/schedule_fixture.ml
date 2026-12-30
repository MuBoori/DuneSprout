open Framework_db
module S = Framework_schedule
module R = Framework_schedule_postgres
module P = Postgres
module M = Framework_migrate.Migration

let make ~slot ~name payload =
  Result.get_ok (S.create ~slot ~name ~every_minutes:1 ~job:Demo_work_submission.job payload)

let concurrent = make ~slot:1 ~name:"concurrent" Demo_work_submission.Count
let uncertain = make ~slot:2 ~name:"uncertain" Demo_work_submission.Summary
let rotating = make ~slot:3 ~name:"rotating" Demo_work_submission.Count
let altered = make ~slot:1 ~name:"concurrent" Demo_work_submission.Summary
let catalog = Result.get_ok (S.catalog [S.Entry uncertain;S.Entry rotating;S.Entry concurrent])
let application_migration = M.create ~version:"20261205090000" ~name:"install_scheduler"
  ~up:(R.schema @ [R.provision concurrent;R.provision uncertain;R.provision rotating]) ~down:None

let fail error = failwith (Error.code error)
let checked = function Ok value -> value | Error error -> fail error
let json value = Yojson.Basic.to_string value |> print_endline
let state name = `Assoc ["state",`String name]
let receipt name (record:R.receipt) = `Assoc [
  "state",`String name; "minute",`String (Int64.to_string record.minute);
  "job_id",`String (Int64.to_string record.job_id)]
let report = function
  | Ok result -> json result
  | Error (R.Database error) -> json (state (Error.code error))
  | Error (R.Commit_unknown attempted) -> json (`Assoc ["state",`String "commit_unknown";
      "minute",Option.fold ~none:`Null ~some:(fun value -> `String (Int64.to_string value)) attempted])

let of_outcome = function
  | R.Disabled -> state "disabled" | R.Maintenance -> state "maintenance"
  | R.Not_due -> state "not_due" | R.Window_elapsed -> state "window_elapsed"
  | R.Dispatched value -> receipt "dispatched" value
  | R.Already_dispatched value -> receipt "already_dispatched" value

let of_observation = function
  | R.Recorded value -> receipt "recorded" value
  | R.Not_observed -> state "not_observed" | R.Evidence_expired -> state "evidence_expired"

let serve args =
  Eio_main.run @@ fun env ->
  let stdenv = (env :> Caqti_eio.stdenv) in
  match args with
  | ["migrate"] ->
      let config = checked (P.Config.local_migration ~uri:(Sys.getenv "FRAMEWORK_MIGRATION_DATABASE_URL") ()) in
      let manifest = M.manifest (M.entries Demo_data.App_migrations.manifest @ [application_migration]) in
      (match Framework_migrate.Migrator.up ~stdenv config manifest with
       | Ok _ -> () | Error e -> failwith (Framework_migrate.Migrator.code e))
  | ("run" | "status" as command) :: name :: rest ->
      if command = "run" &&
          (Sys.getenv_opt "FRAMEWORK_ENV" <> Some "test" || Sys.getenv_opt "FRAMEWORK_TEST_ENABLE_SCHEDULE" <> Some "yes")
      then json (state "disabled")
      else
        let declaration = if name = "altered" then S.Entry altered else Option.get (S.find catalog name) in
        let S.Entry declaration = declaration in
        (* Both demo declarations have the same typed producer adapter, whose
           evidence columns are codec-encoded rather than payload-specific. *)
        let config = checked (P.Config.local_runtime ~uri:(Sys.getenv "FRAMEWORK_TEST_SCHEDULER_URI")
          ~user:"framework_schedule_runner" ()) in
        checked (P.with_pool ~stdenv config (fun pool ->
          let registry = Result.get_ok Demo_work_registry.registry in
          let scheduler = Result.get_ok (R.bind ~pool registry declaration Work_item_repository.adapter) in
          (match command,rest with
           | "run",[] -> R.run scheduler |> Result.map of_outcome |> report
           | "status",[minute] -> R.status scheduler ~minute:(Int64.of_string minute) |> Result.map of_observation |> report
           | _ -> invalid_arg "fixture schedule arguments");
          Ok ()))
  | _ -> invalid_arg "fixture operation"

let () =
  match Array.to_list Sys.argv |> List.tl with
  | ["list"] -> json (S.discover catalog)
  | args -> serve args
